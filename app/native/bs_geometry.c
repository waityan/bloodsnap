/* bs_geometry.c — 选区几何纯逻辑(点坐标,左上原点)。无平台依赖。 */
#include "bs_capture.h"

#include <math.h>

static double dmin(double a, double b) { return a < b ? a : b; }
static double dmax(double a, double b) { return a > b ? a : b; }
static double clampd(double v, double lo, double hi) {
    return v < lo ? lo : (v > hi ? hi : v);
}

BSRect bs_rect_normalize(double x1, double y1, double x2, double y2) {
    BSRect r;
    r.x = dmin(x1, x2);
    r.y = dmin(y1, y2);
    r.w = fabs(x2 - x1);
    r.h = fabs(y2 - y1);
    return r;
}

bool bs_rect_is_valid(BSRect r) {
    return isfinite(r.x) && isfinite(r.y) && isfinite(r.w) && isfinite(r.h)
        && r.w > 0 && r.h > 0;
}

BSRect bs_rect_clamp(BSRect r, BSRect bounds, double min_size) {
    if (min_size < 1) min_size = 1;
    /* 尺寸:不小于 min_size,不大于 bounds( bounds 本身更小时以 bounds 为准) */
    r.w = clampd(r.w, dmin(min_size, bounds.w), bounds.w);
    r.h = clampd(r.h, dmin(min_size, bounds.h), bounds.h);
    r.x = clampd(r.x, bounds.x, bounds.x + bounds.w - r.w);
    r.y = clampd(r.y, bounds.y, bounds.y + bounds.h - r.h);
    return r;
}

BSRect bs_rect_move(BSRect r, double dx, double dy, BSRect bounds) {
    r.x += dx;
    r.y += dy;
    return bs_rect_clamp(r, bounds, 1);
}

BSRect bs_rect_nudge(BSRect r, double dx, double dy, BSRect bounds) {
    return bs_rect_move(r, dx, dy, bounds);
}

BSRect bs_rect_resize(BSRect r, int handle, double dx, double dy,
                      BSRect bounds, double min_size) {
    if (min_size < 1) min_size = 1;
    double left = r.x, top = r.y, right = r.x + r.w, bottom = r.y + r.h;
    switch (handle) {
        case BS_HANDLE_NW: left += dx; top += dy; break;
        case BS_HANDLE_N:  top += dy; break;
        case BS_HANDLE_NE: right += dx; top += dy; break;
        case BS_HANDLE_E:  right += dx; break;
        case BS_HANDLE_SE: right += dx; bottom += dy; break;
        case BS_HANDLE_S:  bottom += dy; break;
        case BS_HANDLE_SW: left += dx; bottom += dy; break;
        case BS_HANDLE_W:  left += dx; break;
        case BS_HANDLE_MOVE: return bs_rect_move(r, dx, dy, bounds);
        default: return r;
    }
    /* 不翻转:动边不得越过对边 min_size;再钳制进 bounds(对边随之可能微移,
       仅当选区贴 bounds 边且向外拖时发生,属预期) */
    if (handle == BS_HANDLE_NW || handle == BS_HANDLE_W || handle == BS_HANDLE_SW)
        left = dmin(left, right - min_size);
    if (handle == BS_HANDLE_NE || handle == BS_HANDLE_E || handle == BS_HANDLE_SE)
        right = dmax(right, left + min_size);
    if (handle == BS_HANDLE_NW || handle == BS_HANDLE_N || handle == BS_HANDLE_NE)
        top = dmin(top, bottom - min_size);
    if (handle == BS_HANDLE_SW || handle == BS_HANDLE_S || handle == BS_HANDLE_SE)
        bottom = dmax(bottom, top + min_size);

    BSRect out = { left, top, right - left, bottom - top };
    /* 钳制:先把动边拉回 bounds,不整体平移(保对边固定) */
    if (out.x < bounds.x) { out.w -= bounds.x - out.x; out.x = bounds.x; }
    if (out.y < bounds.y) { out.h -= bounds.y - out.y; out.y = bounds.y; }
    if (out.x + out.w > bounds.x + bounds.w) out.w = bounds.x + bounds.w - out.x;
    if (out.y + out.h > bounds.y + bounds.h) out.h = bounds.y + bounds.h - out.y;
    if (out.w < min_size) out.w = dmin(min_size, bounds.w);
    if (out.h < min_size) out.h = dmin(min_size, bounds.h);
    return out;
}

bool bs_point_in_rect(BSRect r, BSPoint p) {
    return p.x >= r.x && p.x <= r.x + r.w && p.y >= r.y && p.y <= r.y + r.h;
}

int bs_hit_handle(BSRect r, BSPoint p, double tolerance) {
    double xs[3] = { r.x, r.x + r.w / 2, r.x + r.w };
    double ys[3] = { r.y, r.y + r.h / 2, r.y + r.h };
    /* 手柄编号与 (col,row) 对应表 */
    static const int handle_at[3][3] = {
        { BS_HANDLE_NW, BS_HANDLE_N,  BS_HANDLE_NE },
        { BS_HANDLE_W,  BS_HANDLE_NONE, BS_HANDLE_E },
        { BS_HANDLE_SW, BS_HANDLE_S,  BS_HANDLE_SE }
    };
    for (int row = 0; row < 3; row++) {
        for (int col = 0; col < 3; col++) {
            int h = handle_at[row][col];
            if (h == BS_HANDLE_NONE) continue;
            if (fabs(p.x - xs[col]) <= tolerance &&
                fabs(p.y - ys[row]) <= tolerance)
                return h;
        }
    }
    return bs_point_in_rect(r, p) ? BS_HANDLE_MOVE : BS_HANDLE_NONE;
}

int bs_snap_nearest(double v, const double *targets, int count,
                    double threshold, double exclude, bool has_exclude,
                    double *out_value) {
    if (out_value) *out_value = v;
    if (!targets || count <= 0 || threshold <= 0 || !isfinite(v))
        return -1;
    int best = -1;
    double best_dist = threshold;
    for (int i = 0; i < count; i++) {
        double t = targets[i];
        if (!isfinite(t)) continue;
        if (has_exclude && t == exclude) continue;
        double dist = fabs(t - v);
        if (dist <= best_dist) {
            best = i;
            best_dist = dist;
        }
    }
    if (best >= 0 && out_value) *out_value = targets[best];
    return best;
}

BSIntRect bs_rect_to_pixels(BSRect r, double scale) {
    if (scale <= 0) scale = 1;
    BSIntRect out;
    out.x = (int32_t)floor(r.x * scale);
    out.y = (int32_t)floor(r.y * scale);
    int32_t x2 = (int32_t)ceil((r.x + r.w) * scale);
    int32_t y2 = (int32_t)ceil((r.y + r.h) * scale);
    out.w = x2 - out.x;
    out.h = y2 - out.y;
    if (out.w < 1) out.w = 1;
    if (out.h < 1) out.h = 1;
    return out;
}

BSRect bs_rect_appkit_to_display(BSRect r, BSRect frame) {
    BSRect out;
    out.x = r.x - frame.x;
    out.y = frame.h - (r.y - frame.y) - r.h;
    out.w = r.w;
    out.h = r.h;
    return out;
}

BSRect bs_rect_display_to_appkit(BSRect r, BSRect frame) {
    BSRect out;
    out.x = frame.x + r.x;
    out.y = frame.y + frame.h - r.y - r.h;
    out.w = r.w;
    out.h = r.h;
    return out;
}
