#pragma once
#include <algorithm>
#include <atomic>
#include <cmath>
#include <cstring>
#include <vector>
#include <memory>

// All times are Core Animation seconds, including GPU and drawable timestamps.
// Main-thread fields are read on the main queue. Metal callbacks publish
// individual fields atomically, and retain their own row past the snapshot.
struct FrameTrace {
    double link = 0, target = 0, tick = 0, scene = 0, requested = 0, worker = 0, ready = 0, encode = 0, commit = 0;
    std::atomic<double> gpuStart{}, gpuEnd{}, blitStart{}, blitEnd{}, shown{}, notified{};
    unsigned requestFrame = 0, number = 0;

    bool covered = false;
    double period = 0;

    struct Summary {
        unsigned presented = 0, hidden = 0, early = 0, within = 0, late = 0, unknown = 0;
        unsigned intervals = 0, empty = 0;
        double longest = 0;
    };

    static Summary summarize(const std::vector<std::shared_ptr<FrameTrace>> &rows) {
        struct Image { double time, finished, period; };
        std::vector<Image> images;
        std::vector<double> hidden, links;
        for (const auto &row : rows) {
            if (row->covered) hidden.push_back(row->scene);
            if (row->link > 0 && (links.empty() || row->link > links.back())) links.push_back(row->link);
            const double time = row->shown.load();
            if (time > 0) images.push_back({time, row->blitEnd.load(), row->period});
        }
        std::sort(images.begin(), images.end(), [](const Image &a, const Image &b) { return a.time < b.time; });
        Summary out;
        out.presented = images.size();
        for (size_t i = 1; i < images.size(); ++i) {
            const auto &image = images[i];
            const double previous = images[i - 1].time;
            const double gap = image.time - previous;
            out.longest = std::max(out.longest, gap);
            // Allow 10 us of timestamp rounding at the refresh boundary.
            if (image.period <= 0 || gap <= image.period + 0.000010) continue;
            const auto it = std::lower_bound(hidden.begin(), hidden.end(), previous);
            if (it != hidden.end() && *it < image.time) ++out.hidden;
            else if (image.finished <= 0) ++out.unknown;
            else if (image.finished <= previous) ++out.early;
            else if (image.finished <= previous + image.period) ++out.within;
            else ++out.late;
        }
        // Only count whole display-link windows bracketed by observed presentations.
        size_t next = 0;
        for (size_t i = 1; i < links.size() && !images.empty(); ++i) {
            if (links[i-1] < images.front().time || links[i] > images.back().time) continue;
            while (next < images.size() && images[next].time <= links[i-1]) ++next;
            if (next == images.size() || images[next].period <= 0 ||
                std::abs(links[i] - links[i-1] - images[next].period) > 0.05 * images[next].period) continue;
            ++out.intervals;
            if (images[next].time > links[i]) ++out.empty;
        }
        return out;
    }

    static std::shared_ptr<FrameTrace> begin(id<GeaMetalFramePacing> host) {
        static const char *mode = std::getenv("GEA_METAL_FRAME_TRACE");
        if (!mode) return {};
        static const bool minute = std::strcmp(mode, "minute") == 0;
        // Leave a trailing second to bracket the last refresh of the minute.
        static const int duration = minute ? 61 : 10;
        static const double origin = CACurrentMediaTime() + (minute ? 12 : 2);
        const double now = CACurrentMediaTime();
        if (now < origin || now >= origin + duration) return {};
        static std::vector<std::shared_ptr<FrameTrace>> rows;
        if (rows.empty()) {
            rows.reserve(minute ? 8192 : 1024);
            // Give in-flight presentation callbacks another second to drain.
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (duration + 1) * NSEC_PER_SEC), dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
                // Detach only after the main thread has finished the last row.
                __block std::vector<std::shared_ptr<FrameTrace>> snapshot;
                dispatch_sync(dispatch_get_main_queue(), ^{ snapshot.swap(rows); });
                const auto stats = summarize(snapshot);
                std::fprintf(stderr, "[gea.gaps] scenes=%zu presented=%u max_ms=%.3f covered=%u ready_before_previous=%u ready_within_period=%u late=%u unknown=%u link_intervals=%u empty=%u\n",
                             snapshot.size(), stats.presented, stats.longest * 1000, stats.hidden, stats.early,
                             stats.within, stats.late, stats.unknown, stats.intervals, stats.empty);
                const char *mode = std::getenv("GEA_METAL_FRAME_TRACE");
                if (mode && std::strcmp(mode, "summary") == 0) return;
                auto ms = [](double t) { return t ? (t - origin) * 1000 : -1.; };
                std::fprintf(stderr, "[gea.trace] epoch=%.6f id link target tick scene gpuStart gpuEnd requestFrame requested worker ready encode commit blitStart blitEnd shown notified covered period_ms\n",
                             NSDate.date.timeIntervalSince1970 - (CACurrentMediaTime() - origin));
                for (const auto &r : snapshot) {
                    std::fprintf(stderr, "[gea.row] %u %.3f %.3f %.3f %.3f %.3f %.3f %u %.3f %.3f %.3f %.3f %.3f %.3f %.3f %.3f %.3f %d %.3f\n",
                        r->number, ms(r->link), ms(r->target), ms(r->tick), ms(r->scene), ms(r->gpuStart), ms(r->gpuEnd),
                        r->requestFrame, ms(r->requested), ms(r->worker), ms(r->ready), ms(r->encode), ms(r->commit),
                        ms(r->blitStart), ms(r->blitEnd), ms(r->shown), ms(r->notified), int(r->covered), r->period * 1000);
                }

            });
        }
        if (rows.size() >= 65536) return {};
        auto r = std::make_shared<FrameTrace>();
        rows.push_back(r);
        r->number = rows.size();
        r->scene = now;
        if ([host respondsToSelector:@selector(geaTraceTick)] && [host respondsToSelector:@selector(geaTraceLink)] &&
            [host respondsToSelector:@selector(geaTraceTarget)]) {
            r->link = host.geaTraceLink;
            r->target = host.geaTraceTarget;
            r->tick = host.geaTraceTick;
        }
        return r;
    }
};
