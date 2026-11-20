// Something for the compiler to do: a compute shader with a constant buffer, textures, a loop,
// and math it folds at compile time (so its floating point has to be right).
#include "shader.hlsli"

cbuffer Params : register(b0) {
    float2 scale;
    uint radius;
};
Texture2D<float4> src : register(t0);
RWTexture2D<unorm float4> dst : register(u0);

[numthreads(8, 8, 1)]
void main(uint3 id : SV_DispatchThreadID) {
    uint w, h;
    src.GetDimensions(w, h);
    if (id.x >= w || id.y >= h) return;
    float4 sum = 0;
    float total = 0;
    for (uint i = 0; i <= radius; i++) {
        const float weight = gaussian(i / (float)(radius + 1));
        sum += weight * src.Load(int3(min(id.x + i, w - 1), id.y, 0));
        total += weight;
    }
    dst[id.xy] = pow(saturate(sum / total), 1.0 / 2.2) * float4(scale, sin(pi / 5.0), 1);
}
