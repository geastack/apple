import assert from 'node:assert/strict'
import fs from 'node:fs'
import os from 'node:os'
import path from 'node:path'
import test from 'node:test'

import { collectFontFaces } from '../font-faces.mjs'

function fixture() {
  const root = fs.realpathSync(fs.mkdtempSync(path.join(os.tmpdir(), 'gea-ios-font-faces-')))
  const write = (file, contents = '') => {
    fs.mkdirSync(path.dirname(path.join(root, file)), { recursive: true })
    fs.writeFileSync(path.join(root, file), contents)
    return path.join(root, file)
  }
  return { root, write }
}

test('an app gets the fonts of its own rules and of the stylesheets it imports from a package', () => {
  const { root, write } = fixture()
  try {
    const appRoot = path.join(root, 'app')
    const own = write('app/fonts/Own.ttf')
    write('app/src/app.css', "@font-face { font-family: 'Own'; src: url('../fonts/Own.ttf'); }\n")
    // Never read: build output and installed packages under the app's folder.
    write('app/dist/stale.css', "@font-face { font-family: 'Stale'; src: url('../fonts/Own.ttf'); }\n")
    write('app/node_modules/pkg/pkg.css', "@font-face { font-family: 'Unused'; src: url('../../fonts/Own.ttf'); }\n")
    const medium = write('ui/fonts/Brand-Medium.ttf')
    const bold = write('ui/fonts/Brand-Bold.otf')
    const packageCss = write('ui/css/fonts.css', [
      "/* @font-face { font-family: 'Commented'; src: url('../fonts/Brand-Medium.ttf'); } */",
      "@font-face { font-family: 'Brand'; src: url('../fonts/Brand-Medium.ttf'); }",
      '@font-face { font-family: "Brand Bold"; src: url("../fonts/Brand-Bold.otf?v=2"); }',
      "@font-face { font-family: 'Remote'; src: url('https://example.test/remote.ttf'); }",
      "@font-face { font-family: 'Missing'; src: url('../fonts/Missing.ttf'); }",
      "@font-face { font-family: 'Own'; src: url('../fonts/Brand-Bold.otf'); }",
      '',
    ].join('\n'))
    const moduleGraphPath = write('graph/gea-module-graph.json', JSON.stringify({
      modules: [
        { id: path.join(appRoot, 'src/index.tsx'), file: path.join(appRoot, 'src/index.tsx'), imports: [{ specifier: 'ui/fonts.css', resolvedId: packageCss }] },
        { id: packageCss + '?direct', file: packageCss, imports: [] },
      ],
    }))

    const { faces, files } = collectFontFaces({ appRoot, moduleGraphPath })
    assert.deepEqual(faces, { own: 'Own.ttf', brand: 'Brand-Medium.ttf', 'brand bold': 'Brand-Bold.otf' })
    assert.deepEqual(files, [own, medium, bold].map((file) => ({ file, name: path.basename(file) })))

    // Without a module graph only the app's own rules are known.
    assert.deepEqual(collectFontFaces({ appRoot, moduleGraphPath: path.join(root, 'none.json') }).faces, { own: 'Own.ttf' })
  } finally {
    fs.rmSync(root, { recursive: true, force: true })
  }
})

test('a rule naming a file that is bundled already adds no second copy', () => {
  const { root, write } = fixture()
  try {
    const appRoot = path.join(root, 'app')
    const staged = write('app/assets/fonts/Own.ttf')
    write('app/src/app.css', "@font-face { font-family: 'Own'; src: url('../assets/fonts/Own.ttf'); }\n")
    assert.deepEqual(collectFontFaces({ appRoot, staged: [staged] }), { faces: { own: 'Own.ttf' }, files: [] })

    // The same font under another path, as two packages can bring it.
    write('app/other/own.ttf')
    write('app/src/other.css', "@font-face { font-family: 'Other'; src: url('../other/own.ttf'); }\n")
    assert.deepEqual(collectFontFaces({ appRoot, staged: [staged] }), { faces: { own: 'Own.ttf', other: 'Own.ttf' }, files: [] })
  } finally {
    fs.rmSync(root, { recursive: true, force: true })
  }
})

test('two fonts of one file name both go into the bundle', () => {
  const { root, write } = fixture()
  try {
    const appRoot = path.join(root, 'app')
    const staged = write('pkg/Regular.ttf', 'a package resource')
    const inter = write('app/inter/Regular.ttf', 'inter')
    // Differs from the others in case only: the same path on a Mac's disk.
    const roboto = write('app/roboto/regular.ttf', 'roboto')
    write('app/fonts.css', [
      "@font-face { font-family: 'Inter'; src: url('inter/Regular.ttf'); }",
      "@font-face { font-family: 'Roboto'; src: url('roboto/regular.ttf'); }",
      "@font-face { font-family: 'Inter Again'; src: url('inter/Regular.ttf'); }",
      '',
    ].join('\n'))
    const { faces, files } = collectFontFaces({ appRoot, staged: [staged] })
    assert.match(faces.inter, /^Regular-[0-9a-f]{12}\.ttf$/)
    assert.match(faces.roboto, /^regular-[0-9a-f]{12}\.ttf$/)
    assert.equal(faces['inter again'], faces.inter)
    assert.deepEqual(files, [{ file: inter, name: faces.inter }, { file: roboto, name: faces.roboto }])
    const names = ['Regular.ttf', ...files.map(({ name }) => name)].map((name) => name.toLowerCase())
    assert.equal(new Set(names).size, 3)
  } finally {
    fs.rmSync(root, { recursive: true, force: true })
  }
})

test('the usable file of a src list is found', () => {
  const { root, write } = fixture()
  try {
    const appRoot = path.join(root, 'app')
    for (const name of ['a.woff2', 'a.ttf', 'My Font.ttf', '100%.ttf', 'b.otf', 'c.ttf', 'old.ttf']) write(`app/fonts/${name}`, name)
    fs.mkdirSync(path.join(appRoot, 'fonts/folder.ttf'))
    write('app/fonts.css', `
      @font-face { font-family: List; src: local('A'), url('fonts/a.woff2') format('woff2'), url('fonts/a.ttf') format('truetype'); }
      @font-face { font-family: 'Encoded'; src: url('fonts/My%20Font.ttf'); }
      @font-face { font-family: 'Percent'; src: url('fonts/100%.ttf'); }
      @font-face { font-family: 'Inline'; src: url(data:font/woff2;base64,AAAA) format('woff2'), url(fonts/b.otf); }
      @font-face { font-family: 'Last'; src: url('fonts/old.ttf'); src: url('fonts/old.eot?#iefix'), url('fonts/c.ttf'); }
      @font-face { font-family: 'Folder'; src: url('fonts/folder.ttf'); }
      @font-face { font-family: 'Other Property'; --gea-font-source: url('fonts/a.ttf'); src: url('fonts/a.woff2'); }
    `)
    assert.deepEqual(collectFontFaces({ appRoot }).faces, {
      list: 'a.ttf', encoded: 'My Font.ttf', percent: '100%.ttf', inline: 'b.otf', last: 'c.ttf',
    })
  } finally {
    fs.rmSync(root, { recursive: true, force: true })
  }
})
