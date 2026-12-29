import { expect, test } from 'bun:test'

test('Emmet expands HTML and CSS with one caret', () => {
  for (const [syntax, input, output] of [
    ['html', 'ul>li.item$*2', '<ul>\n    <li class="item1">\x01</li>\n    <li class="item2"></li>\n</ul>'],
    ['html', '<main>a', '<main><a href="\x01"></a>'],
    ['jsx', 'div.box', '<div className="box">\x01</div>'],
    ['sass', 'm10', 'margin: 10px\x01'],
    ['css', 'm10', 'margin: 10px;\x01'],
  ]) {
    const proc = Bun.spawnSync([process.execPath, `${import.meta.dir}/expand.js`, syntax, input])
    expect(proc.exitCode).toBe(0)
    expect(proc.stdout.toString()).toBe(output)
  }
})
