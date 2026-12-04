--========================================================
-- @title JKK_ColorBlend
-- @author Junki Kim
-- @noindex
-- 색 섞기(blend) 계산만 담은 공용 모듈. 다른 전역 상태/사이드이펙트 없음.
--========================================================

local RPR = reaper

local function BlendRGBA(col1, col2, t, alpha_override_255)
    if not RPR.ImGui_ColorConvertU32ToDouble4 then return col1 end
    local r1, g1, b1, a1 = RPR.ImGui_ColorConvertU32ToDouble4(col1)
    local r2, g2, b2, a2 = RPR.ImGui_ColorConvertU32ToDouble4(col2)
    local out_a = alpha_override_255 and (alpha_override_255 / 255.0) or (a1 + (a2 - a1) * t)
    return RPR.ImGui_ColorConvertDouble4ToU32(
        r1 + (r2 - r1) * t,
        g1 + (g2 - g1) * t,
        b1 + (b2 - b1) * t,
        math.max(0, math.min(1, out_a))
    )
end

return { BlendRGBA = BlendRGBA }
