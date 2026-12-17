import fs from 'node:fs'
import path from 'node:path'
import {createHash} from 'node:crypto'
import {fileURLToPath} from 'node:url'

// Consume the actual CLI apps-inspect record, not a second app registry.
// Shared by the macOS, iOS/tvOS and watchOS builds: every entry must name a
// file whose real path is inside the app's real folder, so a symlink may only
// point within the app. The CLI blanks an entry it rejects (absolute, outside
// the app, or holding ';'), and a blank one must fail here, not resolve to the
// app's own folder.
const CONTROL=/[\x00-\x1f\x7f]/
export function appCompilerPlugins(app) {
 if(!app||typeof app.root!=='string'||!path.isAbsolute(app.root))throw Error('Missing absolute app root for compiler plugins')
 const entries=app.compilerPlugins??[]
 if(!Array.isArray(entries))throw Error('Invalid app compilerPlugins')
 const root=fs.realpathSync(app.root)
 const paths=[]
 for(const entry of entries){
  if(entry==='')throw Error('Invalid gea.compilerPlugins entry: one is not a path inside the app (absolute, outside the app, or holding ";")')
  if(typeof entry!=='string')throw Error('Invalid gea.compilerPlugins entry (not a string): '+JSON.stringify(entry))
  if(CONTROL.test(entry))throw Error('Invalid gea.compilerPlugins entry (holds a control character): '+JSON.stringify(entry))
  if(path.isAbsolute(entry)||entry.split(/[\\/]/).includes('..'))throw Error('Invalid gea.compilerPlugins entry (not a path inside the app): '+JSON.stringify(entry))
  const file=fs.realpathSync(path.resolve(app.root,entry))
  if(!file.startsWith(root+path.sep))throw Error('Invalid gea.compilerPlugins entry '+JSON.stringify(entry)+' (leads outside the app, to '+file+')')
  if(!fs.statSync(file).isFile())throw Error('Invalid gea.compilerPlugins entry (not a file): '+file)
  if(CONTROL.test(file))throw Error('Invalid gea.compilerPlugins entry (leads to a path holding a control character): '+JSON.stringify(file))
  if(!paths.includes(file))paths.push(file)
 }
 const hash=createHash('sha256').update('gea-app-compiler-plugins-v1\0')
 for(const file of paths)hash.update(file).update('\0').update(fs.readFileSync(file)).update('\0')
 return {paths,fingerprint:hash.digest('hex')}
}

// Run as a command whether it was reached through its real path or through a
// symlink (an app's node_modules/@geastack/apple can be one): compare real
// paths, or a symlinked run would print nothing and the build would go on
// without the app's plugins.
const invokedAsCommand=(()=>{
 if(!process.argv[1])return false
 try{return fs.realpathSync(process.argv[1])===fs.realpathSync(fileURLToPath(import.meta.url))}
 catch{return false}
})()
// node app-compiler-plugins.mjs <apps-inspect-json> [--lines]: the record as
// JSON, or with --lines the paths alone, one per line (an entry holding a
// control character, a line break included, is refused above).
if(invokedAsCommand){
 let plugins
 try{plugins=appCompilerPlugins(JSON.parse(process.argv[2]))}
 catch(error){process.stderr.write('app compiler plugins: '+error.message+'\n');process.exit(1)}
 process.stdout.write(process.argv[3]==='--lines'?plugins.paths.map((file)=>file+'\n').join(''):JSON.stringify(plugins))
}
