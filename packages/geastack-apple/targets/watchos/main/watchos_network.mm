// SPDX-License-Identifier: Apache-2.0
/* targets/watchos/main/watchos_network.mm
 * fetch() for the watch through URLSession: the same synchronous seam as
 * targets/macos/main/macos_network.mm (strong overrides of the weak hooks in
 * host/host/fetch.cpp), without the macOS Wi-Fi status driver, which needs
 * SystemConfiguration. Plain HTTP(S) through URLSession is high-level
 * networking, which watchOS allows every app (TN3135); WebSockets are not.
 */

#import <Foundation/Foundation.h>

#include "host/fetch.h"

#include <cstdio>
#include <mutex>
#include <string>
#include <vector>

namespace {

thread_local gea::host::FetchRequestInit t_pending_init;
thread_local bool t_has_pending_init = false;

// One shared session for every caller: NSURLSession is thread-safe and pools
// keep-alive connections per host across threads, so sequential tile fetches
// pay the TCP + TLS handshake once (same effect the ESP backend gets from its
// per-task esp_http_client) while worker threads still fetch in parallel.
NSURLSession *sharedSession()
{
	static NSURLSession *session;
	static dispatch_once_t once;
	dispatch_once(&once, ^{
		NSURLSessionConfiguration *config = [NSURLSessionConfiguration defaultSessionConfiguration];
		config.HTTPAdditionalHeaders = @{ @"User-Agent": @"gea-watchos/1.0" };
		config.timeoutIntervalForRequest = 30.0;
		session = [NSURLSession sessionWithConfiguration:config];
	});
	return session;
}

gea::host::FetchResponse sessionFetch(const std::string &url, const gea::host::FetchRequestInit &init)
{
	gea::host::FetchResponse response;
	NSURL *requestUrl = [NSURL URLWithString:[NSString stringWithUTF8String:url.c_str()] ?: @""];
	if (!requestUrl) {
		std::fprintf(stderr, "[watchos net] fetch rejected malformed url %s\n", url.c_str());
		return response;
	}

	NSMutableURLRequest *request = [NSMutableURLRequest requestWithURL:requestUrl];
	const std::string method = init.method.empty() ? "GET" : init.method;
	request.HTTPMethod = [NSString stringWithUTF8String:method.c_str()] ?: @"GET";
	if (init.timeout_ms > 0) request.timeoutInterval = init.timeout_ms / 1000.0;
	for (const auto &kv : init.headers) {
		NSString *name = [NSString stringWithUTF8String:kv.first.c_str()];
		NSString *value = [NSString stringWithUTF8String:kv.second.c_str()];
		if (name && value) [request setValue:value forHTTPHeaderField:name];
	}
	if (!init.body.empty() && method != "GET" && method != "HEAD") {
		request.HTTPBody = [NSData dataWithBytes:init.body.data() length:init.body.size()];
	}

	// Park this thread until the completion handler fires on the session's own
	// delegate queue. Redirects are followed and gzip/deflate bodies decoded by
	// the session before the handler runs.
	dispatch_semaphore_t done = dispatch_semaphore_create(0);
	__block NSData *body = nil;
	__block NSHTTPURLResponse *httpResponse = nil;
	__block NSError *error = nil;
	NSURLSessionDataTask *task = [sharedSession()
	    dataTaskWithRequest:request
	      completionHandler:^(NSData *taskData, NSURLResponse *taskResponse, NSError *taskError) {
		      body = taskData;
		      if ([taskResponse isKindOfClass:[NSHTTPURLResponse class]]) {
			      httpResponse = (NSHTTPURLResponse *)taskResponse;
		      }
		      error = taskError;
		      dispatch_semaphore_signal(done);
	      }];
	[task resume];
	dispatch_semaphore_wait(done, DISPATCH_TIME_FOREVER);

	if (error) {
		std::fprintf(stderr, "[watchos net] fetch %s failed: %s\n", url.c_str(),
		             error.localizedDescription.UTF8String ?: "unknown error");
		return response;
	}
	if (httpResponse) {
		const NSInteger code = httpResponse.statusCode;
		response.status = static_cast<double>(code);
		response.ok = code >= 200 && code < 300;
		response.status_text = std::string([NSHTTPURLResponse localizedStringForStatusCode:code].UTF8String ?: "");
		NSDictionary *headerFields = httpResponse.allHeaderFields;
		for (id name in headerFields) {
			id value = headerFields[name];
			if ([name isKindOfClass:[NSString class]] && [value isKindOfClass:[NSString class]]) {
				response.headers[std::string([(NSString *)name UTF8String] ?: "")] =
				    std::string([(NSString *)value UTF8String] ?: "");
			}
		}
	}
	if (body.length > 0) {
		const auto *bytes = static_cast<const std::uint8_t *>(body.bytes);
		response.body.assign(bytes, bytes + body.length);
	}
	return response;
}

}  // namespace

namespace gea::framework::host {

// Strong overrides of the weak desktop-fallback hooks in host/host/fetch.cpp.
void test_record_request(const std::string &, const gea::host::FetchRequestInit &init)
{
	t_pending_init = init;
	t_has_pending_init = true;
}

gea::host::FetchResponse test_canned_response(const std::string &url)
{
	gea::host::FetchRequestInit init;
	if (t_has_pending_init) {
		init = std::move(t_pending_init);
		t_pending_init = {};
		t_has_pending_init = false;
	}
	return sessionFetch(url, init);
}

}  // namespace gea::framework::host
