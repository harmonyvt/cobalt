#include <metal_stdlib>
using namespace metal;

// Mirrors DioramaMesh.Vertex. Both float3 fields have 16-byte alignment.
struct RoomVertex {
    float3 position;
    float3 normal;
    float4 surface;
};

struct RoomPixel {
    float4 clip [[position]];
    float3 point;
    float3 normal;
    float4 surface;
};

vertex RoomPixel livingRoomVertex(uint id [[vertex_id]],
                                  device const RoomVertex *mesh [[buffer(0)]],
                                  constant float4x4 &camera [[buffer(1)]]) {
    RoomVertex v = mesh[id];
    return {camera * float4(v.position, 1.0), v.position, v.normal, v.surface};
}

static float contact(float2 delta, float2 radius) {
    float2 d = delta / radius;
    return exp(-dot(d, d));
}

// See DioramaLight.uniforms. Room Y points up, while the first row of the
// sampled picture is at the top. Both panels share these world coordinates.
struct ScreenLight {
    float4 zones[9];
    float4 mean;
    float4 screen; // center X/Y, half width/height
};

static float3 screenLight(float3 p, float3 n, constant ScreenLight &tv) {
    float2 offset = p.xy - tv.screen.xy;
    float2 extent = tv.screen.zw;
    float2 uv = saturate(0.5 + float2(0.5, -0.5) * offset / (extent + 0.32 * abs(p.z)));
    // Overlapping quadratic weights keep a soft wash across the wall, with a
    // greater share of the entire picture reaching distant furniture.
    float2 a = (1.0 - uv) * (1.0 - uv), b = 2.0 * uv * (1.0 - uv), c = uv * uv;
    float3 top = tv.zones[0].rgb * a.x + tv.zones[1].rgb * b.x + tv.zones[2].rgb * c.x;
    float3 mid = tv.zones[3].rgb * a.x + tv.zones[4].rgb * b.x + tv.zones[5].rgb * c.x;
    float3 low = tv.zones[6].rgb * a.x + tv.zones[7].rgb * b.x + tv.zones[8].rgb * c.x;
    float3 spill = mix(top * a.y + mid * b.y + low * c.y, tv.mean.rgb,
                       0.20 + 0.60 * smoothstep(0.0, 3.0, p.z));

    // An extended emitter, with softer indirect light behind the set. The
    // smaller CRT lights less of the room and its screen is offset to the left.
    float2 nearest = clamp(offset, -0.72 * extent, 0.72 * extent);
    float3 ray = float3(nearest - offset, -p.z);
    float d2 = dot(ray, ray);
    float facing = saturate(dot(n, ray) * rsqrt(d2 + 0.065));
    float area = extent.x * extent.y;
    float strength = area * (0.38 + 1.45 * facing) / (0.72 + 0.29 * d2);
    // Keep bright cuts from blowing out the wall while retaining distant bounce.
    float3 radiance = spill * strength;
    return radiance * (1.38 / (1.0 + 0.54 * max(radiance.r, max(radiance.g, radiance.b))));
}

fragment half4 livingRoomFragment(RoomPixel in [[stage_in]], constant ScreenLight &tv [[buffer(0)]]) {
    float3 p = in.point;
    float3 n = normalize(in.normal);
    float3 color = in.surface.rgb;
    int material = int(round(in.surface.w));
    if (material == 3) {
        return half4(half3(color * (1.04 + 0.23 * n.y)), 1);
    }

    float3 lamp = float3(1.80, 1.51, -0.07) - p;
    float warm = (0.20 + saturate(dot(n, normalize(lamp)))) / (0.42 + dot(lamp, lamp));
    float3 screen = screenLight(p, n, tv);
    float overhead = saturate(dot(n, normalize(float3(-0.46, 0.85, 0.32))));
    float3 light = float3(0.32, 0.30, 0.40) + overhead * 0.27;
    light += float3(0.81, 0.44, 0.12) * warm + screen * 0.92;

    if (material == 1) {
        float grain = p.z * 135.0 + p.y * 185.0 + 2.0 * sin(p.x * 8.0 + p.z * 20.0);
        color *= 1.0 + 0.055 * sin(grain) + 0.03 * sin(2.3 * grain);
    } else if (material == 2) {
        float rib = (p.x + p.y * 0.3 + p.z * 0.16) * 225.0;
        color *= 1.0 + 0.075 * sin(rib) / (1.0 + fwidth(rib));
    }
    if (p.y < 0.04) {
        // Soft contact under the low table, sofa, console and the lamp.
        light *= 1.0 - 0.69 * contact(p.xz - float2(0, 1.21), float2(0.65, 0.63));
        light *= 1.0 - 0.80 * contact(p.xz - float2(0, 2.88), float2(1.14, 1.1));
        light *= 1.0 - 0.68 * contact(p.xz, float2(1.71, 0.46));
        light *= 1.0 - 0.64 * contact(float2(abs(p.x), p.z) - float2(1.81, 0), float2(0.36));
    }
    if (abs(p.y - 0.503) < 0.002) {
        light *= 1.0 - 0.65 * contact(p.xz - float2(-0.19, 1.23), float2(0.24, 0.21));
        light *= 1.0 - 0.66 * contact(p.xz - float2(0.25, 1.21), float2(0.14, 0.13));
    }
    float3 bounce = float3(0.15, 0.055, 0.014) * warm + screen * 0.24;
    return half4(half3(color * light + bounce), 1);
}
