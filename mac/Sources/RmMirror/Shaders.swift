/// The Metal shaders, compiled from this string at runtime rather than shipped
/// as a .metal file, because SwiftPM's handling of Metal sources in a resource
/// bundle is inconsistent across toolchains. It costs a few milliseconds once.
enum Shaders {
    static let source = """
        #include <metal_stdlib>
        using namespace metal;

        struct Varyings {
            float4 position [[position]];
            float2 uv;
        };

        // Full-window quad. `fit` preserves the aspect ratio by letting the
        // texture coordinates run past 0...1 in the margins, rather than by
        // shrinking the quad, so that a theme's backdrop carries on past the
        // page. Rotation is in 90-degree steps, and turning the coordinates
        // rather than the pixels keeps it free.
        vertex Varyings mirror_vertex(uint id [[vertex_id]],
                                      constant float4 &fit [[buffer(0)]],
                                      constant int &steps [[buffer(1)]]) {
            float2 corner = float2((id & 1) ? 1.0 : -1.0, (id & 2) ? 1.0 : -1.0);

            float2 page = corner / fit.xy;
            float2 uv = float2((page.x + 1.0) * 0.5, (1.0 - page.y) * 0.5);
            for (int i = 0; i < steps; i++) {
                uv = float2(uv.y, 1.0 - uv.x);
            }

            Varyings out;
            out.position = float4(corner, 0.0, 1.0);
            out.uv = uv;
            return out;
        }

        struct Theme {
            float4 paper;  // w: 0 as sent, 1 recolored, 2 christmas
            float4 mid;
            float4 ink;
            float4 view;   // width and height in points, pixels per point
        };

        static float2 hash2(float2 p) {
            float3 q = fract(p.xyx * float3(0.1031, 0.1030, 0.0973));
            q += dot(q, q.yzx + 33.33);
            return fract((q.xx + q.yz) * q.zy);
        }

        // How much of a point is covered by a row of fir trees. `up` is the
        // height above the row's ground, `size` a tree's width and height.
        static float firs(float x, float up, float2 size, float seed) {
            float cell = floor(x / size.x);
            float2 h = hash2(float2(cell, seed));
            float t = up / (size.y * (0.65 + 0.35 * h.x));
            if (t < 0.0 || t >= 1.0) return 0.0;
            // Three tiers, each flaring out again wider than the last one ended.
            float tier = floor(t * 3.0);
            float halfWidth = mix(0.40 - 0.09 * tier, 0.18 - 0.09 * tier, fract(t * 3.0));
            float off = abs((x / size.x - cell) - 0.5 - 0.12 * (h.y - 0.5)) - halfWidth;
            return smoothstep(0.5, -0.5, off * size.x);
        }

        // A winter night, used as the page itself so that handwriting is
        // always drawn over it. Everything stays well below the brightness of
        // the ink: legible first, festive second.
        static float3 winter_night(float3 base, float2 p, float2 size) {
            float3 color = base * mix(0.8, 1.2, p.y / size.y);
            float unit = clamp(size.y / 700.0, 0.75, 1.6);
            float up = size.y - p.y;

            // Two rows of firs, rooted in a drift that hides where they end.
            float drift = unit * (19.0 + 7.0 * sin(p.x * 0.009 / unit + 1.0));
            color = mix(color, float3(0.05, 0.27, 0.20),
                        firs(p.x + 17.0, up - drift + 3.0, unit * float2(38.0, 92.0), 3.0));
            color = mix(color, float3(0.02, 0.14, 0.105),
                        firs(p.x, up - drift + 3.0, unit * float2(58.0, 70.0), 7.0));
            color = mix(color, mix(float3(0.20, 0.40, 0.37), float3(0.13, 0.31, 0.27),
                                   saturate(1.0 - up / drift)),
                        smoothstep(0.5, -0.5, up - drift));

            // Fairy lights, swagged along the top. A whole number of swags, so
            // the string always ends at the corners.
            const float bulbs = 5.0;
            float swags = max(2.0, round(size.x / 180.0));
            float span = size.x / swags;
            float u = fract(p.x / span);
            float wire = 5.0 + 15.0 * 4.0 * u * (1.0 - u);
            color = mix(color, float3(0.01, 0.08, 0.06),
                        smoothstep(1.2, 0.2, abs(p.y - wire)));

            float index = floor(p.x / span * bulbs);
            float bulbU = fract((index + 0.5) / bulbs);
            float2 bulb = float2((index + 0.5) * span / bulbs,
                                 5.0 + 15.0 * 4.0 * bulbU * (1.0 - bulbU) + 6.5);
            float2 to = p - bulb;
            const float3 hues[4] = {
                float3(0.95, 0.22, 0.20), float3(1.0, 0.76, 0.28),
                float3(0.36, 0.86, 0.46), float3(0.38, 0.68, 1.0) };
            float3 hue = hues[int(index) & 3];
            // Some a little brighter than others, as if caught mid-twinkle.
            float lit = mix(0.6, 1.0, hash2(float2(index, 5.0)).x);
            // The glow dies out within half a gap, so only the nearest bulb
            // ever has to be looked at.
            float glow = saturate(1.0 - length(to) / (0.5 * span / bulbs));
            color += hue * 0.45 * glow * glow * lit;
            float shape = length(to / float2(3.2, 5.0));
            color = mix(color, mix(hue, float3(1.0), 0.45 * saturate(1.0 - shape * 1.4))
                                   * mix(0.8, 1.0, lit),
                        smoothstep(1.12, 0.88, shape));
            return saturate(color);
        }

        fragment float4 mirror_fragment(Varyings in [[stage_in]],
                                        constant Theme &theme [[buffer(0)]],
                                        texture2d<float> image [[texture(0)]],
                                        sampler s [[sampler(0)]]) {
            // Past the edge of the page is more blank page.
            bool onPage = all(in.uv >= 0.0) && all(in.uv <= 1.0);
            float3 sent = onPage ? image.sample(s, in.uv).rgb : float3(1.0);
            if (theme.paper.w < 0.5) return float4(sent, 1.0);

            float3 paper = theme.paper.rgb;
            if (theme.paper.w > 1.5) {
                paper = winter_night(paper, in.position.xy / theme.view.z,
                                     theme.view.xy);
            }
            // Recolor by brightness alone, then put back whatever color there
            // was. Inverting the channels instead would turn a yellow
            // highlight blue, and keeping its brightness would leave white
            // ink unreadable on it.
            float luma = dot(sent, float3(0.2126, 0.7152, 0.0722));
            float t = (1.0 - luma) * 2.0;
            float3 color = t < 1.0 ? mix(paper, theme.mid.rgb, t)
                                   : mix(theme.mid.rgb, theme.ink.rgb, t - 1.0);
            return float4(saturate(color + (sent - luma)), 1.0);
        }

        struct PointerVaryings {
            float4 position [[position]];
            float2 local;
        };

        // A square around the pen, with `local` running -1...1 across it.
        // `shape` is the centre and the half-size, both in clip space.
        vertex PointerVaryings pointer_vertex(uint id [[vertex_id]],
                                              constant float4 &shape [[buffer(0)]]) {
            float2 corner = float2((id & 1) ? 1.0 : -1.0, (id & 2) ? 1.0 : -1.0);
            PointerVaryings out;
            out.position = float4(shape.xy + corner * shape.zw, 0.0, 1.0);
            out.local = corner;
            return out;
        }

        // A solid red dot with a soft glow, premultiplied. The rim is
        // antialiased with the derivative so it stays crisp at any scale.
        fragment float4 pointer_fragment(PointerVaryings in [[stage_in]],
                                         constant float &strength [[buffer(0)]]) {
            float d = length(in.local);
            float edge = fwidth(d);
            float dot = 1.0 - smoothstep(0.33 - edge, 0.33 + edge, d);
            float glow = 0.45 * pow(saturate(1.0 - d), 2.0);
            float alpha = max(dot, glow) * strength;
            // A hot, slightly paler centre, the way a laser spot reads.
            float3 red = float3(1.0, 0.13, 0.08);
            float3 color = mix(red, float3(1.0, 0.75, 0.7), (1.0 - smoothstep(0.0, 0.2, d)) * dot);
            return float4(color * alpha, alpha);
        }
        """
}
