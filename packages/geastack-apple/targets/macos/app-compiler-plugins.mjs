import fs from 'node:fs'
import path from 'node:path'
import {createHash} from 'node:crypto'
import {fileURLToPath} from 'node:url'

// Consume the actual CLI apps-inspect record, not a second app registry.
// Shared by the macOS, iOS/tvOS and watchOS builds: every entry must be a file
// inside the app. The CLI blanks an entry it rejects (absolute, outside the
// app, or holding ';'), and a blank one must fail here, not resolve to the
// app's own folder.
export function appCompilerPlugins(app) {
 if(!app||typeof app.root!=='string'||!path.isAbsolute(app.root))throw Error('Missing absolute app root for compiler plugins')
 const entries=app.compilerPlugins??[]
 if(!Array.isArray(entries))throw Error('Invalid app compilerPlugins')
 const paths=[]
 for(const entry of entries){
  if(entry==='')throw Error('gea.compilerPlugins has an entry that is not a path inside the app (absolute, outside the app, or holding ";")')
  if(typeof entry!=='string'||/[\x00-\x1f\x7f]/.test(entry)||path.isAbsolute(entry)||entry.split(/[\\/]/).includes('..'))throw Error('Invalid declared app compiler plugin')
  const file=fs.realpathSync(path.resolve(app.root,entry))
  if(!fs.statSync(file).isFile())throw Error('Declared app compiler plugin is not a file: '+file)
  if(/[\x00-\x1f\x7f]/.test(file))throw Error('Declared app compiler plugin path holds a control character: '+JSON.stringify(file))
  if(!paths.includes(file))paths.push(file)
 }
 const hash=createHash('sha256').update('gea-app-compiler-plugins-v1\0')
 for(const file of paths)hash.update(file).update('\0').update(fs.readFileSync(file)).update('\0')
 return {paths,fingerprint:hash.digest('hex')}
}
// node app-compiler-plugins.mjs <apps-inspect-json> [--lines]: the record as
// JSON, or with --lines the paths alone, one per line (an entry holding a
// control character, a line break included, is refused above).
if(process.argv[1]&&path.resolve(process.argv[1])===fileURLToPath(import.meta.url)){
 let plugins
 try{plugins=appCompilerPlugins(JSON.parse(process.argv[2]))}
 catch(error){process.stderr.write('app compiler plugins: '+error.message+'\n');process.exit(1)}
 process.stdout.write(process.argv[3]==='--lines'?plugins.paths.map((file)=>file+'\n').join(''):JSON.stringify(plugins))
}
