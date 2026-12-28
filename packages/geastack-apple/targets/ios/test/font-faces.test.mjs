import assert from 'node:assert/strict'
import fs from 'node:fs'
import { createRequire } from 'node:module'
import os from 'node:os'
import path from 'node:path'
import test from 'node:test'

import { collectFontFaces } from '../../shared/font-faces.mjs'

function fixture() {
  const root = fs.realpathSync(fs.mkdtempSync(path.join(os.tmpdir(), 'gea-ios-font-faces-')))
  const write = (file, contents = '') => {
    fs.mkdirSync(path.dirname(path.join(root, file)), { recursive: true })
    fs.writeFileSync(path.join(root, file), contents)
    return path.join(root, file)
  }
  return { root, write }
}

test('an app gets the fonts of its own rules and of the stylesheets it imports from a package', async () => {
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

    const { faces, files } = await collectFontFaces({ appRoot, moduleGraphPath })
    assert.deepEqual(faces, { own: 'Own.ttf', brand: 'Brand-Medium.ttf', 'brand bold': 'Brand-Bold.otf' })
    assert.deepEqual(files, [own, medium, bold].map((file) => ({ file, name: path.basename(file) })))

    // Without a module graph only the app's own rules are known.
    assert.deepEqual((await collectFontFaces({ appRoot, moduleGraphPath: path.join(root, 'none.json') })).faces, { own: 'Own.ttf' })
  } finally {
    fs.rmSync(root, { recursive: true, force: true })
  }
})

test('a rule naming a file that is bundled already adds no second copy', async () => {
  const { root, write } = fixture()
  try {
    const appRoot = path.join(root, 'app')
    const staged = write('app/assets/fonts/Own.ttf')
    write('app/src/app.css', "@font-face { font-family: 'Own'; src: url('../assets/fonts/Own.ttf'); }\n")
    assert.deepEqual(await collectFontFaces({ appRoot, staged: [staged] }), { faces: { own: 'Own.ttf' }, files: [] })

    // The same font under another path, as two packages can bring it.
    write('app/other/own.ttf')
    write('app/src/other.css', "@font-face { font-family: 'Other'; src: url('../other/own.ttf'); }\n")
    assert.deepEqual(await collectFontFaces({ appRoot, staged: [staged] }), { faces: { own: 'Own.ttf', other: 'Own.ttf' }, files: [] })
  } finally {
    fs.rmSync(root, { recursive: true, force: true })
  }
})

test('two fonts of one file name both go into the bundle', async () => {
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
    const { faces, files } = await collectFontFaces({ appRoot, staged: [staged] })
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

test('the usable file of a src list is found', async () => {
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
    assert.deepEqual((await collectFontFaces({ appRoot })).faces, {
      list: 'a.ttf', encoded: 'My Font.ttf', percent: '100%.ttf', inline: 'b.otf', last: 'c.ttf',
    })
  } finally {
    fs.rmSync(root, { recursive: true, force: true })
  }
})

test('a family with several rules is drawn with its regular, Latin file', async () => {
  const { root, write } = fixture()
  try {
    const appRoot = path.join(root, 'app')
    for (const name of ['light', 'medium', 'bold', 'italic', 'cyrillic', 'latin', 'variable']) write(`app/${name}.ttf`, name)
    write('app/fonts.css', `
      @font-face { font-family: 'Brand'; font-weight: 700; src: url(bold.ttf); }
      @font-face { font-family: 'Brand'; font-weight: 300; src: url(light.ttf); }
      @font-face { font-family: 'Brand'; font-weight: 500; src: url(medium.ttf); }
      @font-face { font-family: 'Slanted'; font-style: italic; src: url(italic.ttf); }
      @font-face { font-family: 'Slanted'; font-weight: bold; src: url(bold.ttf); }
      @font-face { font-family: 'Split'; src: url(cyrillic.ttf); unicode-range: U+0301, U+0400-045F; }
      @font-face { font-family: 'Split'; src: url(latin.ttf); unicode-range: U+00??, U+2000-206F; }
      @font-face { font-family: 'Range'; font-weight: 600 900; src: url(bold.ttf); }
      @font-face { font-family: 'Range'; font-weight: 100 900; src: url(variable.ttf); }
      @font-face { font-family: 'Only Bold'; font-weight: 700; src: url(bold.ttf); }
      @font-face { font-family: 'Unreadable'; font-weight: 400; src: url(missing.ttf); }
      @font-face { font-family: 'Unreadable'; font-weight: 700; src: url(bold.ttf); }
    `)
    const { faces, files } = await collectFontFaces({ appRoot })
    assert.deepEqual(faces, {
      brand: 'medium.ttf', slanted: 'bold.ttf', split: 'latin.ttf', range: 'variable.ttf', 'only bold': 'bold.ttf', unreadable: 'bold.ttf',
    })
    // The files no family is drawn with stay out of the bundle.
    assert.deepEqual(files.map(({ name }) => name).sort(), ['bold.ttf', 'latin.ttf', 'medium.ttf', 'variable.ttf'])
  } finally {
    fs.rmSync(root, { recursive: true, force: true })
  }
})

test('a bold file with Latin wins over a regular one without', async () => {
  const { root, write } = fixture()
  try {
    const appRoot = path.join(root, 'app')
    for (const name of ['cyrillic', 'latin-bold', 'latin-black']) write(`app/${name}.ttf`, name)
    write('app/latin.woff2', 'web')
    write('app/fonts.css', `
      @font-face { font-family: 'Split'; src: url(cyrillic.ttf); unicode-range: U+0400-045F; }
      @font-face { font-family: 'Split'; font-weight: 900; src: url(latin-black.ttf); unicode-range: U+00??; }
      @font-face { font-family: 'Split'; font-weight: 700; src: url(latin-bold.ttf); unicode-range: U+00??; }
      @font-face { font-family: 'No Latin'; src: url(cyrillic.ttf); unicode-range: U+0400-045F; }
      @font-face { font-family: 'Web Latin'; src: url(cyrillic.ttf); unicode-range: U+0400-045F; }
      @font-face { font-family: 'Web Latin'; src: url(latin.woff2); unicode-range: U+00??; }
    `)
    // As @geastack/core: a family whose Latin is in no usable file is not declared.
    assert.deepEqual((await collectFontFaces({ appRoot })).faces, { split: 'latin-bold.ttf', 'no latin': 'cyrillic.ttf' })
  } finally {
    fs.rmSync(root, { recursive: true, force: true })
  }
})

test('a font comes with its own license, or that of an identical copy', async () => {
  const { root, write } = fixture()
  try {
    const appRoot = path.join(root, 'app')
    write('app/app.css', '')
    write('ui/copies/Mono-Regular.ttf', 'mono')
    write('ui/copies/Other-Bold.ttf', 'staged other')
    const sans = write('ui/fonts/Sans-Bold.ttf', 'sans')
    write('ui/fonts/Mono-Regular.ttf', 'mono')
    write('ui/fonts/Other-Bold.ttf', 'another other')
    const own = write('ui/fonts/Sans-OFL.txt', 'sans license')
    const folder = write('ui/fonts/OFL.txt', 'folder license')
    // The copies are read first and have no license.
    const styles = [
      write('ui/copies/a.css', "@font-face { font-family: Mono; src: url(Mono-Regular.ttf) } @font-face { font-family: Other; src: url(Other-Bold.ttf) }"),
      write('ui/fonts/b.css', "@font-face { font-family: Sans; src: url(Sans-Bold.ttf) } @font-face { font-family: Mono; src: url(Mono-Regular.ttf) } @font-face { font-family: Other; src: url(Other-Bold.ttf) }"),
    ]
    const moduleGraphPath = write('graph.json', JSON.stringify({ modules: styles.map((file) => ({ file, id: file, imports: [] })) }))
    const { files } = await collectFontFaces({ appRoot, moduleGraphPath })
    assert.deepEqual(files.map(({ name, license }) => [name, license]),
      [['Mono-Regular.ttf', folder], ['Other-Bold.ttf', undefined], ['Sans-Bold.ttf', own]])
    assert.equal(files[2].file, sans)
  } finally {
    fs.rmSync(root, { recursive: true, force: true })
  }
})

test('any family name and any file name are safe', async () => {
  const { root, write } = fixture()
  try {
    const appRoot = path.join(root, 'app')
    const first = write('app/a/Font.ttf', 'first')
    const second = write('app/b/Font.ttf', 'second')
    write('app/fonts.css', `
      @font-face { font-family: '__proto__'; src: url(a/Font.ttf); }
      @font-face { font-family: 'constructor'; src: url(b/Font.ttf); }
    `)
    const plain = await collectFontFaces({ appRoot })
    assert.deepEqual(Object.entries(plain.faces).map(([family]) => family), ['__proto__', 'constructor'])
    assert.equal(Object.entries(JSON.parse(JSON.stringify(plain.faces)))[0][1], 'Font.ttf')

    // Another font already has the name the second one would be given.
    const taken = write(`other/${plain.faces.constructor}`, 'third')
    const { faces, files } = await collectFontFaces({ appRoot, staged: [taken] })
    assert.notEqual(faces.constructor, path.basename(taken))
    assert.deepEqual(files.map(({ file }) => file), [first, second])
    assert.equal(new Set([path.basename(taken), ...files.map(({ name }) => name)]).size, 3)
  } finally {
    fs.rmSync(root, { recursive: true, force: true })
  }
})

test('a stylesheet cannot bundle a font from outside its project', async () => {
  const { root, write } = fixture()
  try {
    write('private/Secret.ttf', 'secret')
    write('repo/pnpm-workspace.yaml')
    write('repo/shared/Shared.ttf', 'shared')
    write('repo/node_modules/@scope/fonts/Installed.ttf', 'installed')
    write('repo/node_modules/ui/package.json', '{"name":"ui"}')
    write('repo/app/package.json', '{"name":"app"}')
    write('repo/app/Own.ttf', 'own')
    const appRoot = path.join(root, 'repo/app')
    const collect = (css, packageCss = '') => {
      write('repo/app/app.css', `@import '../node_modules/ui/ui.css'; ${css}`)
      write('repo/node_modules/ui/ui.css', packageCss)
      return collectFontFaces({ appRoot })
    }
    const face = (family, file) => `@font-face { font-family: '${family}'; src: url('${file}'); }`
    // The workspace's own files and installed packages.
    assert.deepEqual((await collect(
      face('Shared', '../shared/Shared.ttf') + face('Installed', '../node_modules/@scope/fonts/Installed.ttf'),
      face('Sibling', '../@scope/fonts/Installed.ttf'),
    )).faces, { shared: 'Shared.ttf', installed: 'Installed.ttf', sibling: 'Installed.ttf' })
    await assert.rejects(collect(face('Out', '../../private/Secret.ttf')), /outside the app/)
    await assert.rejects(collect('', face('Out', '../../../private/Secret.ttf')), /outside the app/)
    await assert.rejects(collect('', face('App', '../../app/Own.ttf')), /outside the app/)
  } finally {
    fs.rmSync(root, { recursive: true, force: true })
  }
})

test('stylesheets reached through @import are read', async () => {
  const { root, write } = fixture()
  try {
    const appRoot = path.join(root, 'app')
    write('app/src/app.css', [
      "@import '../../ui/index.css';",
      "@import url(plain/fonts.css);",
      "@import 'https://example.test/web.css';",
      "@import './missing.css';",
      "@font-face { font-family: 'Own'; font-weight: 700; src: url(own.ttf); }",
    ].join('\n'))
    write('app/src/own.ttf', 'own')
    // It imports the first one back: each stylesheet is read once.
    write('ui/index.css', "@import'./fonts.css' layer(base);@import '../app/src/app.css';")
    write('ui/fonts.css', "@font-face { font-family: 'Ui'; src: url(ui.ttf); } @font-face { font-family: 'Own'; src: url(ui.ttf); }")
    write('ui/ui.ttf', 'ui')
    write('app/node_modules/plain/fonts.css', "@font-face { font-family: 'Plain'; src: url(plain.ttf); }")
    write('app/node_modules/plain/plain.ttf', 'plain')
    // The app's own rule wins, though the imported one is more regular.
    assert.deepEqual((await collectFontFaces({ appRoot })).faces, { own: 'own.ttf', ui: 'ui.ttf', plain: 'plain.ttf' })
  } finally {
    fs.rmSync(root, { recursive: true, force: true })
  }
})

// @geastack/core brings the Vite that knows a package's `style` export.
let geaCore = process.env.GEA_CORE || ''
try {
  geaCore ||= path.dirname(createRequire(import.meta.url).resolve('@geastack/core/package.json'))
} catch {
  // Not installed beside this package.
}

test('an @import of a package follows its style export', { skip: !geaCore && '@geastack/core is not resolvable' }, async () => {
  const { root, write } = fixture()
  try {
    const appRoot = path.join(root, 'app')
    write('app/package.json', '{"name":"app"}')
    write('app/app.css', "@import 'brand';")
    write('app/node_modules/brand/package.json', JSON.stringify({ name: 'brand', exports: { '.': { style: './css/all.css' } } }))
    write('app/node_modules/brand/css/all.css', "@font-face { font-family: 'Brand'; src: url(../brand.ttf); }")
    write('app/node_modules/brand/brand.ttf', 'brand')
    assert.deepEqual((await collectFontFaces({ appRoot, geaCore })).faces, { brand: 'brand.ttf' })
  } finally {
    fs.rmSync(root, { recursive: true, force: true })
  }
})
