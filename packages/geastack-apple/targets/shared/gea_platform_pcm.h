// SPDX-License-Identifier: Apache-2.0
#pragma once
#include <cstddef>
#include <string>
#include <vector>

namespace gea::platform::audio {
// Per-stream dynamics before quantization. The stream owner serializes
// configuration and rendering on the same lock as its source.
class StereoDynamics {
	double threshold = 0, knee = 0, slope = 0, attack = 0, release = 0, gain = 1;
public:
	bool configure(double rate, double thresholdDb, double kneeDb, double ratio, double attackSeconds, double releaseSeconds);
	void process(float &left, float &right);
};

struct DecodedPcm {
	double rate = 0;
	std::vector<float> planes[2];
};
bool decodePcm(const unsigned char *bytes, std::size_t length, DecodedPcm &out);
bool decodePcmFile(const std::string &path, DecodedPcm &out);
std::string resourceDirectory();
}
