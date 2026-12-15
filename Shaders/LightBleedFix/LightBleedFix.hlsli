#ifndef LIGHT_BLEED_FIX_HLSLI
#define LIGHT_BLEED_FIX_HLSLI

namespace LightBleedFix
{
	static const uint LightFlag = (1u << 16);

	struct OccluderLight
	{
		float3 PositionWS;  // absolute world position (NOT camera-relative)
		float Radius;       // radius the cube was built with
		uint Slot;          // cube index in the cube array
		uint Enabled;       // 0 = unused entry
		float2 Pad;
	};

	// t32/t33 are free in Community Shaders 1.8.4 and Open Shaders; they must
	// match CubeDepthMap.h kLbfFirstSlot (32).
	TextureCubeArray<float> CubeDepth : register(t32);
	StructuredBuffer<OccluderLight> Lights : register(t33);

	// Must equal CubeDepthMap.h kCubeMaxLights.
	static const uint MaxLights = 32;
	static const float Bias = 0.01;        // in dist/radius units
	// Must match the constants in Manager.h: kSwingCap (48) + kMaxSwingLimit (72) + 16 margin = 136 units.
	static const float MatchDistSq = 136.0 * 136.0;  // 136 units

	// The cube slot comes from LightLimitFix::LightData::lbfSlot (LightLimitFix.h),
	// written by the Light Bleed Fix plugin into Overlay.h lbfSlot (CS pad1C).
	// The slot is slot + 1; 0 means no cube. No position search, no DebugMode scan.
	// lightPos and pixelPos are camera-relative; cameraPosAdjust converts them to world space.

	// D3D cube face rules: +X(-z,-y) -X(+z,-y) +Y(+x,+z) -Y(+x,-z) +Z(+x,-y) -Z(-x,-y).
	float2 CubeFaceUV(float3 v)
	{
		float3 a = abs(v);
		float2 sc_tc;
		float ma;
		if (a.x >= a.y && a.x >= a.z) { ma = a.x; sc_tc = (v.x > 0) ? float2(-v.z, -v.y) : float2( v.z, -v.y); }
		else if (a.y >= a.z)          { ma = a.y; sc_tc = (v.y > 0) ? float2( v.x,  v.z) : float2( v.x, -v.z); }
		else                          { ma = a.z; sc_tc = (v.z > 0) ? float2( v.x, -v.y) : float2(-v.x, -v.y); }
		return 0.5 * (sc_tc / ma + 1.0);
	}

	// Real cube size, read from the texture: the plugin and the shader can never
	// disagree, and no recompile is needed when the INI size changes.
	float GetCubeSize()
	{
		uint w, h, n;
		CubeDepth.GetDimensions(w, h, n);
		return (float)w;
	}

	// Bilinear PCF: 4 depth compares from one gather, blended by sub-texel position.
	float CompareBilinear(float3 v, float slot, float refDist, float cubeSize, SamplerState samp)
	{
		float4 d = CubeDepth.GatherRed(samp, float4(v, slot));
		// Gather order: x=(-u,+v) y=(+u,+v) z=(+u,-v) w=(-u,-v)
		float4 lit = step(refDist.xxxx, d);           // 1 where refDist <= stored
		float2 f = frac(CubeFaceUV(v) * cubeSize - 0.5);
		float top    = lerp(lit.w, lit.z, f.x);
		float bottom = lerp(lit.x, lit.y, f.x);
		return lerp(top, bottom, f.y);
	}

	float GetVisibility(uint encodedSlot, float3 lightPos, float3 pixelPos, float3 cameraPosAdjust, SamplerState samp)
	{
		// The plugin writes the debug view into every entry, including disabled ones.
		const uint dbg = (uint)Lights[0].Pad.y;
		const float cubeSize = GetCubeSize();

		if (encodedSlot == 0 || encodedSlot > MaxLights)
			return (dbg == 1) ? 0.0 : 1.0;  // no cube for this light yet: vanilla (debug 1 still shows unmatched)

		OccluderLight o = Lights[encodedSlot - 1];
		if (o.Enabled == 0)
			return (dbg == 1) ? 0.0 : 1.0;  // slot released or not built yet

		float3 lightWS = lightPos + cameraPosAdjust;
		float3 dm = lightWS - o.PositionWS;
		if (dot(dm, dm) > MatchDistSq)
			return 1.0;  // guard: stale slot during a one-frame handover

		// The cube was drawn around the light at its build position (o.PositionWS),
		// so the live light position must no longer be used as the cube origin.
		float3 pixelWS = pixelPos + cameraPosAdjust;
		float3 toPixel = pixelWS - o.PositionWS;
		float dist = length(toPixel) / o.Radius;
		float softness = o.Pad.x;
		float stored = 0.0f;

		if (dbg == 4 || dbg == 5 || softness <= 0.001) {
			stored = CubeDepth.SampleLevel(samp, float4(toPixel, (float)o.Slot), 0);
			if (dbg == 4) return saturate(stored);
			if (dbg == 5) return saturate(dist);
		}
		if (dbg == 2)
			return 0.0;
		if (dbg == 3)
			return (dist <= 1.0) ? 1.0 : 0.0;

		if (softness <= 0.001)
			return CompareBilinear(toPixel, (float)o.Slot, dist - Bias, cubeSize, samp);

		float3 dir = normalize(toPixel);
		float3 up = abs(dir.z) < 0.99 ? float3(0, 0, 1) : float3(1, 0, 0);
		float3 right = normalize(cross(up, dir));
		up = cross(dir, right);

		// Tap spacing is one cube texel: the Fibonacci spiral stays ~0.9 texel
		// apart for any count, and the count grows with the soft band, capping
		// at 16. Beyond the cap the remaining steps are broken up by IGN.
		float texel = 2.0 * o.Radius / cubeSize;
		uint taps = (uint)ceil(clamp(4.0 * softness * softness / (texel * texel), 1.0, 16.0));
		if (taps <= 1)
			return CompareBilinear(toPixel, (float)o.Slot, dist - Bias, cubeSize, samp);

		// Rotate the pattern per pixel so leftover tap steps read as fine noise.
		float ang = Random::InterleavedGradientNoise(pixelPos.xy) * 6.28318530718;
		float cs = cos(ang), sn = sin(ang);

		static const float2 Golden16[16] = {
			float2(1.0000000f, 0.0000000f),
			float2(-0.7373689f, 0.6754903f),
			float2(0.0874257f, -0.9961710f),
			float2(0.6084389f, 0.7936008f),
			float2(-0.9847135f, -0.1741820f),
			float2(0.8437553f, -0.5367281f),
			float2(-0.2596043f, 0.9657151f),
			float2(-0.4609070f, -0.8874484f),
			float2(0.9393213f, 0.3430386f),
			float2(-0.9243456f, 0.3815564f),
			float2(0.4238460f, -0.9057343f),
			float2(0.2992839f, 0.9541641f),
			float2(-0.8652112f, -0.5014076f),
			float2(0.9766758f, -0.2147194f),
			float2(-0.5751294f, 0.8180624f),
			float2(-0.1285107f, -0.9917081f)
		};

		float bias = Bias + 0.5 * softness / o.Radius;
		float lit = 0.0;
		[loop] for (uint t = 0; t < taps; t++) {
			float r = sqrt((t + 0.5) / (float)taps);
			float2 dir = float2(cs * Golden16[t].x - sn * Golden16[t].y,
			                    sn * Golden16[t].x + cs * Golden16[t].y);
			float2 p = r * softness * dir;
			float3 d = toPixel + right * p.x + up * p.y;
			lit += CompareBilinear(d, (float)o.Slot, dist - bias, cubeSize, samp);
		}
		return lit / (float)taps;
	}
}

#endif