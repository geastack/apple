#pragma once
#include "gea_metal.h"
#include <mach-o/dyld.h>
#include <filesystem>
#include <cstdlib>
#include "gea_shader_source.h"
extern "C" int geaShaderCompile(const char *,const char *,const char *);
extern "C" const char *geaShaderText(unsigned);

#define GEA_DRIVER_NAME "Metal"
namespace gea::gpu {
using namespace gea::metal;
inline std::filesystem::path resources() {
	uint32_t length = 0;
	_NSGetExecutablePath(nullptr, &length);
	std::vector<char> path(length);
	_NSGetExecutablePath(path.data(), &length);
	return std::filesystem::path(path.data()).parent_path().parent_path() / "Resources";
}
inline bool auditing() {
		const char *flag = std::getenv("GEA_METAL_AUDIT");
		return flag && *flag == '1';
}
inline constexpr auto packExtension = ".metal";
inline bool initialize(Driver &driver, int width, int height, const std::string &) {
	install(driver);
	return driver.Init(nullptr, width, height, 0);
}
inline bool configureFeedback(int program, const std::string &, const std::vector<int> &strides) {
	return feedbackLayout(program, strides);
}
struct ShaderStages {
	static constexpr auto compile = geaShaderCompile;
	static constexpr auto text = geaShaderText;
	bool prepare(std::string &, std::string &, bool feedback, std::string &error) {
		if (feedback) error = "Metal transform feedback unavailable";
		return !feedback;
	}
	template<class Translation>
	bool finish(std::string &vs, std::string &ps, int &, bool, Translation &out, std::string &) {
		out.clipOffset = -1;
		out.vs = std::move(vs);
		out.ps = std::move(ps);
		return true;
	}
};
}
