#!/usr/bin/env bun
import expand, { extract } from 'emmet'

const [syntax, line] = process.argv.slice(2)
const type = ['html', 'jsx'].includes(syntax) ? 'markup' : 'stylesheet'
const match = extract(line, line.length, { type })
if (!match || match.end !== line.length) process.exit(1)

// vro has one caret. Keep defaults for the remaining snippet fields.
let caret = '\x01'
const result = expand(match.abbreviation, {
  syntax,
  type,
  options: {
    'output.indent': '    ',
    'output.field': (_, placeholder) => {
      const field = caret + placeholder
      caret = ''
      return field
    },
  },
})
if (!result) process.exit(1)
process.stdout.write(line.slice(0, match.start) + result + caret)
