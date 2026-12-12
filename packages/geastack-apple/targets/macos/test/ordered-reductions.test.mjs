// Check LLVM's reduction order as well as vectorization. A rounded benchmark
// checksum can hide a one-bit difference from fusion or reassociation.
import assert from 'node:assert/strict'
import { execFileSync } from 'node:child_process'
import { readFileSync } from 'node:fs'

const build = readFileSync(new URL('../build-macos.sh', import.meta.url), 'utf8')
const flags = build.match(/^GEATSC_FP_FLAGS=\(([^)]+)\)$/m)[1].split(' ')
assert.match(build, /generatedArgs=\([^)]*GEATSC_FP_FLAGS/)
assert.equal(build.match(/extra="[^"]*GEATSC_FP_FLAGS/g)?.length, 2, 'Ninja C++ and Objective-C++')
const command = process.platform === 'darwin' ? 'xcrun' : 'clang++'
const args = [
  ...(process.platform === 'darwin' ? ['--sdk', 'macosx', 'clang++'] : []),
  '-target', 'arm64-apple-macos13', '-O2', ...flags, '-x', 'c++', '-S', '-emit-llvm', '-o', '-', '-'
]
const ir = execFileSync(command, args, {
  encoding: 'utf8',
  input: `
    double dot(const double* a, const double* b, int n) {
      double sum = 0;
      for (int i = 0; i < n; ++i) sum += a[i] * b[i];
      return sum;
    }
  `
})
assert.match(ir, /fmul <\d+ x double>/)
assert.match(ir, /call double @llvm\.vector\.reduce\.fadd\./)
assert.doesNotMatch(ir, /\b(?:reassoc|contract|fast)\b|@llvm\.fm(?:a|uladd)\./)
