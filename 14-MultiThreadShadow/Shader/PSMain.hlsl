
Texture2D g_t2dDiffuseMap : register(t0);
Texture2D g_t2dNormalMap : register(t1);
Texture2D g_t2dShadowMap : register(t2);

SamplerState g_SampleWrap : register(s0);
SamplerState g_SampleClamp : register(s1);

#define GRS_NUM_LIGHTS 3
// 接收点深度偏移，用来抑制物体表面的自阴影(acne)。正交深度范围[1,125]，跨度124。
// 阴影Pass改为渲染正面后，阴影图存的是物体朝光源面的深度，这个偏移让接收点在
// 比较时更靠近光源，消除表面条纹。接触处的亮缝(peter-panning)不是这里造成的，
// 而是阴影Pass的剔除模式，见.cpp中阴影PSO的注释。
#define GRS_SHADOW_DEPTH_BIAS 0.002f

struct ST_LIGHT_STATE
{
    float4 v4Position;
    float4 v4Direction;
    float4 v4Color;
    float4 v4Falloff;
    float4x4 mxView;
    float4x4 mxProjection;
};

cbuffer CB_LIGHT_DATA : register(b1)
{
    float4 v3AmbientColor;
    ST_LIGHT_STATE stLights[GRS_NUM_LIGHTS];
    uint bIsSampleShadowMap;
};

struct ST_PS_INPUT
{
    float4 v4Position       : SV_POSITION;
    float4 v4WorldPosition  : TEXCOORD1;
    float2 v2UV             : TEXCOORD0;
    float4 v4Normal         : NORMAL;
    float4 v4Tangent        : TANGENT;
};

//--------------------------------------------------------------------------------------
// 采样法线贴图，转换为有符号法线，并从切线空间变换到世界空间。
//--------------------------------------------------------------------------------------
float3 CalcPerPixelNormal(float2 vTexcoord, float3 vVertNormal, float3 vVertTangent)
{
    vVertNormal = normalize(vVertNormal);
    vVertTangent = normalize(vVertTangent);

    float3 vVertBinormal = normalize(cross(vVertNormal,vVertTangent));

    // 切空间到世界空间的变换矩阵 三行依次是 Tangent/Binormal/Normal
    // HLSL 的 mul(行向量, 矩阵) 等价于 x*Tangent + y*Binormal + z*Normal
    // 注意不能用 float3x3(T,N,B) 再 transpose 那样得到的是三个点积 法线方向会错
    float3x3 mTangentSpaceToWorldSpace = float3x3(vVertTangent, vVertBinormal, vVertNormal);

    // 采样逐像素法线
    float3 vBumpNormal = (float3)g_t2dNormalMap.Sample(g_SampleWrap, vTexcoord);
    // 符号化还原
    vBumpNormal = 2.0f * vBumpNormal - 1.0f;
    //vBumpNormal.z = -vBumpNormal.z;

    return mul(vBumpNormal, mTangentSpaceToWorldSpace);
}

//--------------------------------------------------------------------------------------
// 漫射光照计算，使用角度与距离衰减。
//--------------------------------------------------------------------------------------
float4 CalcLightingColor(float3 vLightPos, float3 vLightDir, float4 vLightColor, float4 vFalloffs, float3 vPosWorld, float3 vPerPixelNormal)
{
    float3 vLightToPixelUnNormalized = vPosWorld - vLightPos;

    // Dist v4Falloff = 0 at vFalloffs.x, 1 at vFalloffs.x - vFalloffs.y
    float fDist = length(vLightToPixelUnNormalized);

    float fDistFalloff = saturate((vFalloffs.x - fDist) / vFalloffs.y);

    // Normalize from here on.
    float3 vLightToPixelNormalized = vLightToPixelUnNormalized / fDist;

    // Angle v4Falloff = 0 at vFalloffs.z, 1 at vFalloffs.z - vFalloffs.w
    float fCosAngle = dot(vLightToPixelNormalized, vLightDir / length(vLightDir));
    float fAngleFalloff = saturate((fCosAngle - vFalloffs.z) / vFalloffs.w);

    // Diffuse contribution.
    float fNDotL = saturate(-dot(vLightToPixelNormalized, vPerPixelNormal));

    return vLightColor * fNDotL * fDistFalloff * fAngleFalloff;
}

//--------------------------------------------------------------------------------------
// 测试有多少像素是在阴影中，使用3x3百分比接近过滤。
// 采样器是POINT 增大滤波核才能真正软化阴影边缘 2x2只有一个纹素范围 容易形成硬边
//--------------------------------------------------------------------------------------
float CalcUnshadowedAmountPCF3x3(int lightIndex, float4 vPosWorld)
{
    // Compute pixel v4Position in light space.
    float4 vLightSpacePos = vPosWorld;
    vLightSpacePos = mul(vLightSpacePos, stLights[lightIndex].mxView);
    vLightSpacePos = mul(vLightSpacePos, stLights[lightIndex].mxProjection);

    vLightSpacePos.xyz /= vLightSpacePos.w;

    // Translate from homogeneous coords to texture coords.
    float2 vShadowTexCoord = 0.5f * vLightSpacePos.xy + 0.5f;
    vShadowTexCoord.y = 1.0f - vShadowTexCoord.y;

    // Depth bias to avoid pixel self-shadowing.
    float vLightSpaceDepth = vLightSpacePos.z - GRS_SHADOW_DEPTH_BIAS;

    float2 vShadowMapDims = float2(2048.0f, 2048.0f); // need to keep in sync with .cpp file
    g_t2dShadowMap.GetDimensions(vShadowMapDims.x, vShadowMapDims.y);

    // 光源视锥之外的像素按完全受光处理 避免clamp采样产生错误的边缘阴影
    if (vShadowTexCoord.x < 0.0f || vShadowTexCoord.x > 1.0f ||
        vShadowTexCoord.y < 0.0f || vShadowTexCoord.y > 1.0f ||
        vLightSpaceDepth < 0.0f || vLightSpaceDepth > 1.0f)
    {
        return 1.0f;
    }

    // 3x3 percentage closer filtering 以当前纹素为中心向四周各扩展一个纹素
    // 3x3共9个点 边缘过渡带从1个纹素扩大到约3个纹素 过渡更柔和
    float2 vTexelUnits = 1.0f / vShadowMapDims;
    float fUnshadowed = 0.0f;

    [unroll]
    for ( int y = -1; y <= 1; y++ )
    {
        [unroll]
        for ( int x = -1; x <= 1; x++ )
        {
            float fDepth = g_t2dShadowMap.Sample( g_SampleClamp
                , vShadowTexCoord + float2( (float)x, (float)y ) * vTexelUnits ).x;
            fUnshadowed += ( fDepth >= vLightSpaceDepth ) ? 1.0f : 0.0f;
        }
    }

    return fUnshadowed / 9.0f;
}

float4 PSMain(ST_PS_INPUT stPSinput) : SV_TARGET
{
    float4 diffuseColor = g_t2dDiffuseMap.Sample(g_SampleWrap, stPSinput.v2UV);

    float3 pixelNormal = CalcPerPixelNormal(stPSinput.v2UV, stPSinput.v4Normal.xyz, stPSinput.v4Tangent.xyz);
    float4 totalLight = v3AmbientColor;

    for (int i = 0; i < GRS_NUM_LIGHTS; i++)
    {
        float4 lightPass = CalcLightingColor(stLights[i].v4Position.xyz
            , stLights[i].v4Direction.xyz
            , stLights[i].v4Color
            , stLights[i].v4Falloff
            , stPSinput.v4WorldPosition.xyz
            , pixelNormal.xyz);

        if ( 1 == bIsSampleShadowMap && i == 0 )
        {
            float fUnshadowed = CalcUnshadowedAmountPCF3x3(i, stPSinput.v4WorldPosition);
            // 阴影区保留一点直射光 避免只剩0.1环境光导致死黑 0.28是天空漫反射的近似
            lightPass *= lerp( 0.28f, 1.0f, fUnshadowed );
        }
        totalLight += lightPass;
    }

    //return float4(pixelNormal, 1.0f);
    //return (pixelNormal.xyz/length(pixelNormal.xyz),1.0f);

    return diffuseColor * saturate(totalLight);
}

//float4 PSMain(ST_PS_INPUT stPSin) : SV_TARGET
//{
//    float3 v3TexelColor = g_t2dDiffuseMap.Sample(g_SampleWrap,stPSin.m_v2UV).rgb;
//    float3 v3Normal = stPSin.m_v4Normal.xyz;
//
//    float3 v3LightColor = 1.0f;
//    // Ambient
//    float3 v3AmbientColor = 0.15f * v3TexelColor;
//    // Diffuse
//    float3 v3LightDir = normalize(g_v4LightPos.xyz - stPSin.m_v4WorldPosition.xyz);
//    float  fDiff = max(dot(v3LightDir, v3Normal), 0.0);
//    float  fDiff = max(dot(v3LightDir, v3Normal), 0.0);
//    float3 v3DiffuseColor = fDiff * v3LightColor;
//    // Specular
//    float3 v3ViewDir = normalize(viewPos - fs_in.FragPos);
//    float3 v3ReflectDir = reflect(-v3LightDir, v3Normal);
//    float3 v3HalfwayDir = normalize(v3LightDir + v3ViewDir);
//    float fSpec = pow(max(dot(v3Normal, v3HalfwayDir), 0.0), 64.0);
//    float3 v3SpecularColor = fSpec * v3LightColor;
//    // 计算阴影
//    float shadow = ShadowCalculation(fs_in.FragPosLightSpace);
//    float3 v3PixelColor = (v3AmbientColor + (1.0 - shadow) * (v3DiffuseColor + v3SpecularColor)) * v3TexelColor;
//
//    return (v3PixelColor.rgb, 1.0f);
//}

