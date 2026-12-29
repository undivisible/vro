import { expect, test } from 'bun:test'
import { readFileSync } from 'node:fs'

const bridge = readFileSync(`${import.meta.dir}/complete.js`, 'utf8')
const clangd = Bun.which('clangd')

function start(server, ext, ...args) {
  const file = `/tmp/vro unsaved ${process.pid}.${ext}`
  return Bun.spawn([process.execPath, '--eval', bridge, server, file, ...args],
    // A cold clangd launch can take longer than the editor's interactive limit.
    { stdin: 'pipe', stdout: 'pipe', stderr: 'pipe', timeout: 90000 })
}

async function complete(server, ext, sources, ...args) {
  const proc = start(server, ext, ...args)
  const reader = proc.stdout.getReader()
  const results = []
  for (const source of sources) {
    const [before, after] = source.split('|')
    const lines = before.split('\n')
    proc.stdin.write(`${lines.length - 1} ${Buffer.byteLength(lines.at(-1))}\n${before}${after}\0`)
    await proc.stdin.flush()
    let output = ''
    do {
      const { done, value } = await reader.read()
      if (done) throw new Error('Bridge exited before reply')
      output += Buffer.from(value).toString()
    } while (output !== '\n' && !output.endsWith('\n\n'))
    results.push(output.slice(0, -1))
  }
  proc.stdin.end()
  expect(await proc.exited).toBe(0)
  expect(await proc.stderr.text()).toBe('')
  return results
}

for (const ext of ['c', 'cpp']) {
  test.skipIf(!clangd)(`clangd follows unsaved .${ext} member edits`, async () => {
    // --sync waits for the AST. A fallback word search would also find window.
    const source = `struct Point { int width; int height; }; int window;
int f(struct Point p) { /* 🙂 */ return p.wi|; }`
    const edits = [source, source.replace('width', 'wingspan')]
    expect(await complete(clangd, ext, edits, '--sync', '--background-index=false'))
      .toEqual(['width\n', 'wingspan\n'])
  }, 95000)
}

test('handles interleaved frames, UTF-16 positions and bounded plain names', async () => {
  const server = `
    function frame(message) {
      const body = JSON.stringify({ jsonrpc: '2.0', ...message })
      return 'Content-Length: ' + Buffer.byteLength(body) + '\\r\\n\\r\\n' + body
    }
    console.error('ignored')
    const log = frame({ method: 'window/logMessage', params: { message: '🙂' } })
    let input = ''
    let initialized = false
    for await (const chunk of Bun.stdin.stream()) {
      input += Buffer.from(chunk).toString()
      if (!initialized && input.includes('"initialize"')) {
        initialized = true
        process.stdout.write(log + frame({ id: 1, result: { capabilities: { textDocumentSync: 2 } } }))
      }
      if (input.includes('"id":4')) {
        if (!input.includes('"method":"textDocument/didChange"') ||
            !input.includes('"version":2') || !input.includes('"text":"b.x"') ||
            !input.includes('"end":{"line":1,"character":7}')) process.exit(1)
        process.stdout.write(frame({ id: 4, result: [] }))
      } else if (input.includes('"id":3')) {
        if (input.includes('textDocument/didChange') || !input.includes('"character":5')) process.exit(1)
        input = ''
        process.stdout.write(frame({ id: 3, result: [{ label: 'fresh' }] }))
      } else if (input.includes('"character":6')) {
        input = ''
        const result = [
          { label: 'foo' }, { label: 'foo' }, { label: 'bar' }, { label: 'fo()' },
          { label: 'foSnippet', insertTextFormat: 2 }, { label: 'foMore', kind: 15 },
          { label: 'foEdit', textEdit: { newText: 'not an identifier' } },
          ...Array.from({ length: 900 }, (_, i) => ({ label: 'fo' + i })),
        ]
        process.stdout.write(log + frame({ id: 2, result }))
      }
    }`
  const [output, moved, empty] = await complete(process.execPath, 'ts',
    ['first\n🙂a.fo|;', 'first\n🙂a.f|o;', 'b.x|'], '--eval', server)
  expect(moved).toBe('fresh\n')
  expect(empty).toBe('')
  expect(output.startsWith('foo\nfoEdit\nfo0\n')).toBe(true)
  expect(output.length).toBeGreaterThan(3490)
  expect(output.length).toBeLessThanOrEqual(3500)
  expect(output.endsWith('\n')).toBe(true)
}, 95000)

test('exits when the server dies with editor stdin still open', async () => {
  const proc = start(process.execPath, 'ts', '--eval', 'process.exit(1)')
  expect(await proc.exited).toBe(1)
})
