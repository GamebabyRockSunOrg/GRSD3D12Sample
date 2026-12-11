struct ST_PS_INPUT
{
    float4 v4Position       : SV_POSITION;
    float4 v4WorldPosition  : TEXCOORD1;
    float2 v2UV             : TEXCOORD0;
    float4 v4Normal         : NORMAL;
    float4 v4Tangent        : TANGENT;
};