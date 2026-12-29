import { dirname, extname } from 'node:path'
import { pathToFileURL } from 'node:url'

// bun --eval has no script name in argv.
const [server, file, ...args] = process.argv.slice(1)
const languages = {
  h: 'c', cc: 'cpp', cxx: 'cpp', hh: 'cpp', hpp: 'cpp', hxx: 'cpp', vsh: 'v',
  m: 'objective-c', mm: 'objective-cpp', cs: 'csharp', rs: 'rust',
  js: 'javascript', mjs: 'javascript', cjs: 'javascript', jsx: 'javascriptreact',
  ts: 'typescript', mts: 'typescript', cts: 'typescript', tsx: 'typescriptreact',
  py: 'python', pyi: 'python', rb: 'ruby', kt: 'kotlin', sh: 'shellscript',
  md: 'markdown', yml: 'yaml', htm: 'html',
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

async function run() {
  const uri = pathToFileURL(file).href
  const ext = extname(file).slice(1).toLowerCase()
  const languageId = languages[ext] ?? ext
  const child = Bun.spawn([server, ...args], { stdin: 'pipe', stdout: 'pipe', stderr: 'ignore' })
  // One request at a time. Keep reading both pipes even while waiting for a reply.
  let input = Promise.withResolvers()
  let reply
  let id = 0

  async function readEditor() {
    const chunks = []
    for await (const chunk of Bun.stdin.stream()) {
      chunks.push(chunk)
      if (chunk.at(-1) !== 0) continue
      input.resolve(Buffer.concat(chunks).toString().slice(0, -1))
      chunks.length = 0
    }
  }

  async function send(message) {
    const body = JSON.stringify({ jsonrpc: '2.0', ...message })
    child.stdin.write(`Content-Length: ${Buffer.byteLength(body)}\r\n\r\n${body}`)
    await child.stdin.flush()
  }

  async function request(method, params) {
    reply = Promise.withResolvers()
    await send({ id: ++id, method, params })
    return reply.promise
  }

  async function readServer() {
    for await (const msg of messages(child.stdout)) {
      if (msg.method) {
        if (msg.id != null) await send({ id: msg.id, error: { code: -32601, message: 'Method not found' } })
      } else if (msg.id === id) {
        reply.resolve(msg.result)
      }
    }
    throw new Error('LSP server closed stdout')
  }

  async function complete() {
    const { capabilities } = await request('initialize', {
      processId: process.pid, rootUri: pathToFileURL(dirname(file)).href, capabilities: {},
    })
    await send({ method: 'initialized', params: {} })
    const sync = capabilities.textDocumentSync
    const incremental = (sync?.change ?? sync) === 2
    let version = 1
    let previous
    let lines
    let end
    while (true) {
      const frame = await input.promise
      input = Promise.withResolvers()
      const newline = frame.indexOf('\n')
      const [line, column] = frame.slice(0, newline).split(' ').map(Number)
      const text = frame.slice(newline + 1)
      if (text !== previous) lines = text.split(/\r\n|\r|\n/)
      // Editor columns are bytes; LSP positions count UTF-16 code units.
      const before = Buffer.from(lines[line]).subarray(0, column).toString()
      const prefix = /[A-Za-z_0-9]*$/.exec(before)[0]
      if (previous === undefined) {
        await send({ method: 'textDocument/didOpen', params: {
          textDocument: { uri, languageId, version, text },
        } })
      } else if (text !== previous) {
        version++
        const change = { text }
        // Replace the entire previous document in one ranged edit.
        if (incremental) change.range = { start: { line: 0, character: 0 }, end }
        await send({ method: 'textDocument/didChange', params: {
          textDocument: { uri, version }, contentChanges: [change],
        } })
      }
      previous = text
      end = { line: lines.length - 1, character: lines.at(-1).length }
      const result = await request('textDocument/completion', {
        textDocument: { uri }, position: { line, character: before.length },
      })
      process.stdout.write(names(result, prefix) + '\n')
    }
  }

  try {
    await Promise.race([readEditor(), readServer(), complete(), child.exited.then(() => {
      throw new Error('LSP server exited')
    })])
  } finally {
    child.kill('SIGKILL')
    await child.exited
  }
}

try {
  await run()
} catch {
  process.exit(1)
}
