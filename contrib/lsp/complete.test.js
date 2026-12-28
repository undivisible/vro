import { expect, test } from 'bun:test'
import { readFileSync } from 'node:fs'

const bridge = readFileSync(`${import.meta.dir}/complete.js`, 'utf8')
const clangd = Bun.which('clangd')

async function complete(server, ext, source, ...args) {
  const [before, after] = source.split('|')
  const lines = before.split('\n')
  const file = `/tmp/vro unsaved ${process.pid}.${ext}`
  const proc = Bun.spawn([process.execPath, '--eval', bridge, server, file,
    String(lines.length - 1), String(Buffer.byteLength(lines.at(-1))), ...args],
    // A cold clangd launch can take longer than the editor's interactive limit.
    { stdin: 'pipe', stdout: 'pipe', stderr: 'pipe', timeout: 90000 })
  proc.stdin.write(before + after + '\0')
  await proc.stdin.flush() // Deliberately don't signal EOF.
  expect(await proc.exited).toBe(0)
  expect(await proc.stderr.text()).toBe('')
  return proc.stdout.text()
}

for (const ext of ['c', 'cpp']) {
  test.skipIf(!clangd)(`clangd completes an unsaved .${ext} member`, async () => {
    // --sync waits for the AST. A fallback word search would also find window.
    const source = `struct Point { int width; int height; }; int window;
int f(struct Point p) { /* 🙂 */ return p.wi|; }`
    expect(await complete(clangd, ext, source, '--sync', '--background-index=false')).toBe('width\n')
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
        process.stdout.write(log + frame({ id: 1, result: { capabilities: {} } }))
      }
      if (input.includes('"character":6')) {
        const result = [
          { label: 'foo' }, { label: 'foo' }, { label: 'bar' }, { label: 'fo()' },
          { label: 'foSnippet', insertTextFormat: 2 }, { label: 'foMore', kind: 15 },
          { label: 'foEdit', textEdit: { newText: 'not an identifier' } },
          ...Array.from({ length: 900 }, (_, i) => ({ label: 'fo' + i })),
        ]
        process.stdout.write(log + frame({ id: 2, result }))
      }
    }`
  const output = await complete(process.execPath, 'ts', '🙂a.fo|;', '--eval', server)
  expect(output.startsWith('foo\nfoEdit\nfo0\n')).toBe(true)
  expect(output.length).toBeGreaterThan(3490)
  expect(output.length).toBeLessThanOrEqual(3500)
  expect(output.endsWith('\n')).toBe(true)
}, 95000)
