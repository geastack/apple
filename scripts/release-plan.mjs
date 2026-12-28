import { join } from 'node:path'
import { execFileSync } from 'node:child_process'
import { readFileSync } from 'node:fs'
export default function register({ checkout, add, hostOnly }) {
  const apple = checkout('apple', 'packages/geastack-apple')
  const tracked = execFileSync('git', ['ls-files'], { cwd: apple, encoding: 'utf8' }).split('\n')
  for (const file of tracked.filter((file) => /(^|\/)(test[-_][^/]*|[^/]*\.test)\.mjs$/.test(file)).sort()) {
    const text = readFileSync(join(apple, file), 'utf8')
    if (process.platform !== 'darwin' && /-framework|xcrun|swiftc|xcodebuild|process\.platform !== 'darwin'/.test(text))
      hostOnly.push(`apple: ${file} (needs macOS)`)
    else if (process.platform === 'win32' && /process\.platform === 'win32'\) \{\s*throw/.test(text))
      hostOnly.push(`apple: ${file} (needs a POSIX host)`)
    else add('apple', file, apple, ['node', file])
  }
}
