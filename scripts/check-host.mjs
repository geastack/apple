import { execFileSync } from 'node:child_process'
import { readFileSync } from 'node:fs'
const tracked = execFileSync('git', ['ls-files'], { encoding: 'utf8' }).split('\n')
for (const file of tracked.filter((file) => /(^|\/)(test[-_][^/]*|[^/]*\.test)\.mjs$/.test(file)).sort()) {
  const text = readFileSync(file, 'utf8')
  if (process.platform !== 'darwin' && /-framework|xcrun|swiftc|xcodebuild|process\.platform !== 'darwin'/.test(text))
    console.log(`NOT RUN: ${file} (needs macOS)`)
  else if (process.platform === 'win32' && /process\.platform === 'win32'\) \{\s*throw/.test(text))
    console.log(`NOT RUN: ${file} (needs a POSIX host)`)
  else execFileSync(process.execPath, [file], { stdio: 'inherit' })
}
