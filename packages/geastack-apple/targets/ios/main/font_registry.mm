#include <TargetConditionals.h>

#import <CoreText/CoreText.h>
#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>

#include "font_registry.h"
#include "graphics/font.h"

#include <algorithm>
#include <cmath>
#include <mutex>

namespace gea::ios {
namespace {

std::once_flag g_registerFontsOnce;

void registerFontURL(NSURL *url)
{
	if (!url) return;
	CFErrorRef err = NULL;
	if (CTFontManagerRegisterFontsForURL((__bridge CFURLRef)url, kCTFontManagerScopeProcess, &err)) return;
	if (!err) return;
	NSError *error = CFBridgingRelease(err);
	if (error.code != kCTFontManagerErrorAlreadyRegistered) {
		NSLog(@"[gea] failed to register font %@: %@", url.lastPathComponent, error.localizedDescription);
	}
}

void registerBundledFontsWithExtension(NSString *extension)
{
	NSArray<NSURL *> *urls = [[NSBundle mainBundle] URLsForResourcesWithExtension:extension subdirectory:nil];
	NSArray<NSURL *> *fontURLs = urls ?: @[];
	for (NSURL *url in fontURLs) registerFontURL(url);
}

void ensureBundledFontsRegistered()
{
	std::call_once(g_registerFontsOnce, [] {
		registerBundledFontsWithExtension(@"ttf");
		registerBundledFontsWithExtension(@"otf");
	});
}

UIFont *fontFromPostScriptNameForFamily(NSString *family, CGFloat size)
{
	NSDictionary *attrs = @{
		(__bridge NSString *)kCTFontFamilyNameAttribute: family,
		(__bridge NSString *)kCTFontSizeAttribute: @(size),
	};
	CTFontDescriptorRef desc = CTFontDescriptorCreateWithAttributes((__bridge CFDictionaryRef)attrs);
	CTFontRef ct = CTFontCreateWithFontDescriptor(desc, size, NULL);
	CFRelease(desc);
	if (!ct) return nil;

	CFStringRef psName = CTFontCopyPostScriptName(ct);
	CFRelease(ct);
	if (!psName) return nil;

	UIFont *font = [UIFont fontWithName:(__bridge NSString *)psName size:size];
	CFRelease(psName);
	return font;
}

// The app's @font-face rules, family (lower case) -> font file in the bundle
// (GeaFontFaces.json, written by generate-xcode-project.mjs). A family in CSS
// is whatever its rule calls it: the file's own names can differ, and several
// files often share one family name, a weight each. So such a family is drawn
// with its rule's file, not with whatever UIKit finds under the name.
NSDictionary<NSString *, NSString *> *declaredFontFaces()
{
	static NSDictionary<NSString *, NSString *> *faces;
	static dispatch_once_t once;
	dispatch_once(&once, ^{
		NSURL *url = [[NSBundle mainBundle] URLForResource:@"GeaFontFaces" withExtension:@"json"];
		NSData *data = url ? [NSData dataWithContentsOfURL:url] : nil;
		id parsed = data ? [NSJSONSerialization JSONObjectWithData:data options:0 error:nil] : nil;
		faces = [parsed isKindOfClass:NSDictionary.class] ? parsed : @{};
	});
	return faces;
}

// The file's first face. A variable font is taken at normal weight: its default
// can be another one (Space Grotesk's is Light).
id descriptorForFontFile(NSString *file)
{
	NSURL *url = [[NSBundle mainBundle] URLForResource:file.stringByDeletingPathExtension withExtension:file.pathExtension];
	NSArray *faces = url ? CFBridgingRelease(CTFontManagerCreateFontDescriptorsFromURL((__bridge CFURLRef)url)) : nil;
	if (faces.count == 0) return nil;
	id descriptor = faces[0];
	CTFontRef font = CTFontCreateWithFontDescriptor((__bridge CTFontDescriptorRef)descriptor, 16, NULL);
	if (!font) return nil;
	NSArray *axes = CFBridgingRelease(CTFontCopyVariationAxes(font));
	CFRelease(font);
	for (NSDictionary *axis in axes) {
		NSNumber *tag = axis[(__bridge NSString *)kCTFontVariationAxisIdentifierKey];
		if (tag.unsignedIntValue != 0x77676874) continue;  // wght
		const double minimum = [axis[(__bridge NSString *)kCTFontVariationAxisMinimumValueKey] doubleValue];
		const double maximum = [axis[(__bridge NSString *)kCTFontVariationAxisMaximumValueKey] doubleValue];
		const CGFloat weight = std::max(minimum, std::min(maximum, 400.0));
		id normal = CFBridgingRelease(CTFontDescriptorCreateCopyWithVariation(
		    (__bridge CTFontDescriptorRef)descriptor, (__bridge CFNumberRef)tag, weight));
		if (normal) descriptor = normal;
	}
	return descriptor;
}

// The fonts made for a family's file, by size. Measuring a text asks for its
// font twice, and a label once more.
UIFont *declaredFontForFamily(NSString *family, CGFloat size)
{
	NSString *file = declaredFontFaces()[family.lowercaseString];
	if (![file isKindOfClass:NSString.class] || file.length == 0) return nil;
	// File -> its descriptor; NSNull when it has none. The font is made from the
	// file, never looked up by name: two files can carry the same names.
	static NSMutableDictionary<NSString *, id> *descriptors;
	if (!descriptors) descriptors = [NSMutableDictionary dictionary];
	id descriptor = descriptors[file];
	if (!descriptor) {
		descriptor = descriptorForFontFile(file) ?: NSNull.null;
		descriptors[file] = descriptor;
	}
	if (descriptor == NSNull.null) return nil;
	static NSMutableDictionary<NSString *, NSMutableDictionary<NSNumber *, UIFont *> *> *fontsByFile;
	if (!fontsByFile) fontsByFile = [NSMutableDictionary dictionary];
	NSMutableDictionary<NSNumber *, UIFont *> *fonts = fontsByFile[file];
	if (!fonts) fonts = fontsByFile[file] = [NSMutableDictionary dictionary];
	UIFont *font = fonts[@(size)];
	if (font) return font;
	// CTFont and UIFont are toll-free bridged.
	font = (UIFont *)CFBridgingRelease(CTFontCreateWithFontDescriptor((__bridge CTFontDescriptorRef)descriptor, size, NULL));
	// An animated font size must not fill it.
	if (fonts.count >= 64) [fonts removeAllObjects];
	if (font) fonts[@(size)] = font;
	return font;
}

UIFont *fontForFamily(NSString *family, CGFloat size)
{
	if (!family || family.length == 0) return nil;

	if (UIFont *declared = declaredFontForFamily(family, size)) return declared;

	for (NSString *fontName in [UIFont fontNamesForFamilyName:family]) {
		UIFont *font = [UIFont fontWithName:fontName size:size];
		if (font) return font;
	}

	UIFont *direct = [UIFont fontWithName:family size:size];
	if (direct) return direct;

	return fontFromPostScriptNameForFamily(family, size);
}

}  // namespace

void ensureFontsRegistered() { ensureBundledFontsRegistered(); }

// Whether UIKit has a face of `family` itself, not the system fallback CoreText
// substitutes for a family it does not know.
bool fontResolvesFamily(NSString *family, CGFloat size)
{
	if (declaredFontForFamily(family, size > 0 ? size : 16)) return true;
	UIFont *font = fontForFamily(family, size > 0 ? size : 16);
	if (!font) return false;
	return [font.familyName caseInsensitiveCompare:family] == NSOrderedSame ||
	       [font.fontName caseInsensitiveCompare:family] == NSOrderedSame;
}

UIFont *fontForId(int fontId, CGFloat sizePt)
{
#if TARGET_OS_TV
	const CGFloat size = sizePt > 0 ? sizePt : [UIFont preferredFontForTextStyle:UIFontTextStyleBody].pointSize;
#else
	const CGFloat size = sizePt > 0 ? sizePt : [UIFont systemFontSize];
#endif
	ensureBundledFontsRegistered();

	const char *familyName = gea::framework::graphics::FontRegistry::familyName(fontId);
	NSString *family = familyName && familyName[0] ? [NSString stringWithUTF8String:familyName] : nil;
	UIFont *font = fontForFamily(family, size);
	return font ?: [UIFont systemFontOfSize:size];
}

}  // namespace gea::ios

extern "C" bool gea_host_measure_text(const char *text,
                                      int maxWidth,
                                      int fontId,
                                      int fontSize,
                                      int *outWidth,
                                      int *outHeight)
{
	if (!outWidth || !outHeight || fontId < 0) return false;
	if (!text || !text[0]) {
		*outWidth = 0;
		*outHeight = 0;
		return true;
	}

	@autoreleasepool {
		const char *familyName = gea::framework::graphics::FontRegistry::familyName(fontId);
		NSString *family = familyName && familyName[0] ? [NSString stringWithUTF8String:familyName] : nil;
#ifdef GEA_EMBEDDED_HAS_GENERATED_FONTS
		// A family UIKit cannot resolve (a CSS alias such as "Outfit M", baked
		// into the binary with no font file in the bundle) would be measured in
		// the system fallback face, while the engine draws it with its baked
		// glyphs: the box comes out narrower than the text and clips it. Leave
		// those to the engine, which measures the face it draws.
		gea::ios::ensureFontsRegistered();
		if (family && !gea::ios::fontResolvesFamily(family, fontSize) &&
		    gea::framework::graphics::FontRegistry::rasterizedFamily(fontId, fontSize).valid()) {
			return false;
		}
#endif
		UIFont *font = gea::ios::fontForId(fontId, fontSize);
		if (!font) return false;

		NSString *str = [NSString stringWithUTF8String:text] ?: @"";
		NSMutableParagraphStyle *paragraph = [[NSMutableParagraphStyle alloc] init];
		paragraph.lineBreakMode = NSLineBreakByWordWrapping;
		NSDictionary *attrs = @{
			NSFontAttributeName: font,
			NSParagraphStyleAttributeName: paragraph,
		};

		UILabel *label = [[UILabel alloc] initWithFrame:CGRectZero];
		label.numberOfLines = 0;
		label.lineBreakMode = NSLineBreakByWordWrapping;
		label.attributedText = [[NSAttributedString alloc] initWithString:str attributes:attrs];
		const CGFloat boundedMax = maxWidth > 0 ? static_cast<CGFloat>(maxWidth) : CGFLOAT_MAX;
		const CGSize measured = [label sizeThatFits:CGSizeMake(boundedMax, CGFLOAT_MAX)];
		*outWidth = static_cast<int>(std::ceil(measured.width) + 1.0);
		*outHeight = static_cast<int>(std::ceil(measured.height) + 1.0);
		return true;
	}
}
