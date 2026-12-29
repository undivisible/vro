import { readSync } from 'node:fs'
import { dirname, extname } from 'node:path'
import { pathToFileURL } from 'node:url'

// bun --eval has no script name in argv.
const [server, file, row, column, ...args] = process.argv.slice(1)
const languages = {
  h: 'c', cc: 'cpp', cxx: 'cpp', hh: 'cpp', hpp: 'cpp', hxx: 'cpp', vsh: 'v',
  m: 'objective-c', mm: 'objective-cpp', cs: 'csharp', rs: 'rust',
  js: 'javascript', mjs: 'javascript', cjs: 'javascript', jsx: 'javascriptreact',
  ts: 'typescript', mts: 'typescript', cts: 'typescript', tsx: 'typescriptreact',
  py: 'python', pyi: 'python', rb: 'ruby', kt: 'kotlin', sh: 'shellscript',
  md: 'markdown', yml: 'yaml', htm: 'html',
}

// The editor keeps the pipe open until the helper exits.
function documentText() {
  const chunks = []
  while (true) {
    const buffer = Buffer.allocUnsafe(65536)
    const n = readSync(0, buffer, 0, buffer.length, null)
    if (!n) throw new Error('Missing document delimiter')
    const chunk = buffer.subarray(0, n)
    const end = chunk.indexOf(0)
    if (end !== -1) return Buffer.concat([...chunks, chunk.subarray(0, end)]).toString()
    chunks.push(chunk)
  }
}

async function* messages(stream) {
  let pending = Buffer.alloc(0)
  for await (const chunk of stream) {
    pending = Buffer.concat([pending, chunk])
    while (true) {
      const end = pending.indexOf('\r\n\r\n')
      if (end < 0) break
      const header = pending.toString('ascii', 0, end)
      const length = Number(/^Content-Length: *(\d+)/im.exec(header)?.[1])
      if (!Number.isSafeInteger(length)) throw new Error('Invalid LSP frame')
      const next = end + 4 + length
      if (pending.length < next) break
      yield JSON.parse(pending.toString('utf8', end + 4, next))
      pending = pending.subarray(next)
    }
  }
}

function names(result, prefix) {
  const seen = new Set()
  let output = ''
  for (const item of result?.items ?? result ?? []) {
    if (item.insertTextFormat === 2 || item.kind === 15) continue
    const name = item.insertText ?? item.label?.trim()
    if (!name || !/^[A-Za-z_][A-Za-z_0-9]*$/.test(name)) continue
    if (!name.startsWith(prefix) || seen.has(name)) continue
    if (output.length + name.length + 1 > 3500) break
    seen.add(name)
    output += name + '\n'
  }
  return output
}

async function complete() {
  const text = documentText()
  const line = Number(row)
  // JavaScript string lengths count UTF-16 code units, the LSP default.
  const before = Buffer.from(text.split('\n')[line]).subarray(0, Number(column)).toString()
  const prefix = /[A-Za-z_0-9]*$/.exec(before)[0]
  const uri = pathToFileURL(file).href
  const ext = extname(file).slice(1).toLowerCase()
  const languageId = languages[ext] ?? ext
  const child = Bun.spawn([server, ...args], { stdin: 'pipe', stdout: 'pipe', stderr: 'ignore' })
  async function send(message) {
    const body = JSON.stringify({ jsonrpc: '2.0', ...message })
    child.stdin.write(`Content-Length: ${Buffer.byteLength(body)}\r\n\r\n${body}`)
    await child.stdin.flush()
  }
  try {
    await send({ id: 1, method: 'initialize', params: {
      processId: process.pid, rootUri: pathToFileURL(dirname(file)).href, capabilities: {},
    } })
    for await (const msg of messages(child.stdout)) {
      if (msg.method) {
        if (msg.id != null) await send({ id: msg.id, error: { code: -32601, message: 'Method not found' } })
      } else if (msg.id === 1) {
        if (msg.error) return ''
        await send({ method: 'initialized', params: {} })
        await send({ method: 'textDocument/didOpen', params: {
          textDocument: { uri, languageId, version: 1, text },
        } })
        await send({ id: 2, method: 'textDocument/completion', params: {
          textDocument: { uri }, position: { line, character: before.length },
        } })
      } else if (msg.id === 2) {
        return names(msg.result, prefix)
      }
    }
    return ''
  } finally {
    child.kill('SIGKILL')
    await child.exited
  }
}

try {
  process.stdout.write(await complete())
} catch {
  process.exitCode = 1
}
