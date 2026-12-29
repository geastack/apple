import assert from 'node:assert/strict'
import { execFileSync } from 'node:child_process'
import { readFileSync } from 'node:fs'
import { fileURLToPath } from 'node:url'

if (process.platform !== 'darwin') process.exit(0)

const app = readFileSync(new URL('../main/macos_main.mm', import.meta.url), 'utf8')
const first = app.indexOf('- (dispatch_block_t)geaBeginGPUFrame', app.indexOf('@implementation AppDelegate'))
const last = app.indexOf('- (void)startFrameTimer', first)
assert.ok(first >= 0 && last > first)

const executable = fileURLToPath(new URL('../../../dist/presentation-queue-test', import.meta.url))
const input = `
#import <Foundation/Foundation.h>
#include <cassert>
namespace gea::macos::thermalright { bool enabled() { return false; } }

constexpr unsigned NSWindowOcclusionStateVisible = 1;
@interface QueueTest : NSObject
@property(nonatomic) BOOL gpuPaced;
@property(nonatomic) unsigned occlusionState;
@property(nonatomic, readonly) QueueTest *window;
@property(nonatomic) NSUInteger framesInFlight;
@property(nonatomic) BOOL frameTimer;
@property(nonatomic) NSUInteger ticks;
@end

@implementation QueueTest
- (QueueTest *)window { return self; }
- (void)tick {
    assert([NSThread isMainThread]);
    ++self.ticks;
}
${app.slice(first, last)}
@end

int main() {
    @autoreleasepool {
        QueueTest *host = [QueueTest new];
        host.frameTimer = YES;
        host.occlusionState = NSWindowOcclusionStateVisible;
        dispatch_block_t first = [host geaBeginGPUFrame];
        dispatch_block_t second = [host geaBeginGPUFrame];
        assert(host.framesInFlight == 2);
        // No drawable or compositor callback exists in this fixture.
        dispatch_async(dispatch_get_global_queue(QOS_CLASS_DEFAULT, 0), ^{
            first();
            second();
        });
        NSDate *deadline = [NSDate dateWithTimeIntervalSinceNow:2];
        while (host.framesInFlight && deadline.timeIntervalSinceNow > 0) {
            [[NSRunLoop mainRunLoop] runUntilDate:[NSDate dateWithTimeIntervalSinceNow:0.01]];
        }
        assert(!host.framesInFlight && host.ticks == 1 && host.gpuPaced);
        host.occlusionState = 0;
        [host geaBeginGPUFrame]();
        [host geaBeginGPUFrame]();
        while (host.framesInFlight && deadline.timeIntervalSinceNow > 0) {
            [[NSRunLoop mainRunLoop] runUntilDate:[NSDate dateWithTimeIntervalSinceNow:0.01]];
        }
        assert(!host.framesInFlight && host.ticks == 1);
    }
}
`

execFileSync('clang++', ['-std=c++20', '-fobjc-arc', '-x', 'objective-c++', '-', '-framework', 'Foundation', '-o', executable], { input })
execFileSync(executable, { timeout: 5000 })
