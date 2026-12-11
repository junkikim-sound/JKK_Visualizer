-- @noindex
-- ReaImGui drawing canvas. Coordinates remain local to the visualizer content.
local M={}
function M.new(r,ctx)
    local g={x=0,y=0,w=1,h=1,dest=-1,mouse_cap=0,mouse_wheel=0,commands={},count=0,images={}}
    local ox,oy,dl=0,0,nil
    local ink=0xFFFFFFFF
    local rgba={1,1,1,1}
    local fonts={}
    local font,size,active_font,active_size
    function g.rebind(new_ctx)
        ctx=new_ctx
        dl=nil
        fonts={}
        font,size,active_font,active_size=nil,nil,nil,nil
        g.commands,g.count={},0
        for _, image in pairs(g.images) do
            image.handle=r.ImGui_CreateImageFromSize(image.w,image.h)
            r.ImGui_Attach(ctx,image.handle)
            image.left,image.right=0,image.w-1
        end
    end
    local function select_font(f,s)
        if active_font==f and active_size==s then return end
        if active_font then r.ImGui_PopFont(ctx);active_font=nil end
        if f then r.ImGui_PushFont(ctx,f,s);active_font,active_size=f,s end
    end
    local function paint(c)
        local k=c[1]
        if k=='text' then
            -- Draw with an explicit font+size instead of the pushed-font state:
            -- ReaImGui 0.10 (dynamic fonts) can mix baked sizes of one font when
            -- several sizes are pushed/popped within a frame.
            if c[6] and c[7] then
                r.ImGui_DrawList_AddTextEx(dl,c[6],c[7],ox+c[2],oy+c[3],c[4],c[5])
            else
                r.ImGui_DrawList_AddText(dl,ox+c[2],oy+c[3],c[4],c[5])
            end
        elseif k=='line' then r.ImGui_DrawList_AddLine(dl,ox+c[2],oy+c[3],ox+c[4],oy+c[5],c[6])
        elseif k=='rect' then
            local fn=c[7] and r.ImGui_DrawList_AddRectFilled or r.ImGui_DrawList_AddRect
            fn(dl,ox+c[2],oy+c[3],ox+c[4],oy+c[5],c[6])
        elseif k=='tri' then
            r.ImGui_DrawList_AddTriangleFilled(dl,ox+c[2],oy+c[3],ox+c[4],oy+c[5],ox+c[6],oy+c[7],c[8])
        elseif k=='image' then
            r.ImGui_DrawList_AddImage(dl,c[2],ox+c[3],oy+c[4],ox+c[5],oy+c[6],c[7],c[8],c[9],c[10],c[11])
        end
    end
    local function emit(...)
        g.count=g.count+1
        local c=g.commands[g.count] or {};g.commands[g.count]=c
        for i=1,select('#',...) do c[i]=select(i,...) end
        paint(c)
    end
    function g.frame(x,y,w,h)
        ox,oy=x,y;g.w,g.h=w,h;dl=r.ImGui_GetWindowDrawList(ctx)
        g.dest=-1
    end
    function g.begin_frame() g.count=0 end
    function g.replay() for i=1,g.count do paint(g.commands[i]) end end
    function g.finish() select_font(nil,nil) end
    function g.set(red,green,blue,alpha)
        rgba[1],rgba[2],rgba[3],rgba[4]=red,green,blue,alpha or 1
        ink=r.ImGui_ColorConvertDouble4ToU32(red,green,blue,alpha or 1)
    end
    function g.line(x1,y1,x2,y2) emit('line',x1,y1,x2,y2,ink) end
    function g.rect(x,y,w,h,fill)
        if w<=0 or h<=0 then return end
        if g.dest<0 then emit('rect',x,y,x+w,y+h,ink,fill==nil or fill~=0);return end
        local image=g.images[g.dest];if not image then return end
        local x0,x1=math.max(0,math.floor(x)),math.min(image.w-1,math.ceil(x+w)-1)
        local y0,y1=math.max(0,math.floor(y)),math.min(image.h-1,math.ceil(y+h)-1)
        if x1<x0 or y1<y0 then return end
        local a=math.max(0,math.min(1,rgba[4]));local inv=1-a
        for py=y0,y1 do
            local base=py*image.w
            for px=x0,x1 do
                local value=ink
                if a<1 then
                    local old=math.tointeger(image.pixels[base+px+1]) or 0
                    local red=math.floor(rgba[1]*255*a+((old>>24)&255)*inv+.5)
                    local green=math.floor(rgba[2]*255*a+((old>>16)&255)*inv+.5)
                    local blue=math.floor(rgba[3]*255*a+((old>>8)&255)*inv+.5)
                    value=(red<<24)|(green<<16)|(blue<<8)|255
                end
                image.pixels[base+px+1]=value
            end
        end
        image.left=math.min(image.left or x0,x0);image.right=math.max(image.right or x1,x1)
    end
    function g.triangle(x1,y1,x2,y2,x3,y3,x4,y4)
        emit('tri',x1,y1,x2,y2,x3,y3,ink)
        if x4 then emit('tri',x1,y1,x3,y3,x4,y4,ink) end
    end
    function g.setpixel(red,green,blue)
        local col=r.ImGui_ColorConvertDouble4ToU32(red,green,blue,1)
        emit('rect',g.x,g.y,g.x+1,g.y+1,col,true)
    end
    -- Fonts attached mid-frame are not usable until the next frame, so text
    -- measured in that frame has wrong metrics. Declare fonts up front with
    -- prefetch(); flush_fonts() (called before ImGui_Begin) creates them while
    -- the frame has not drawn anything yet. A font that still has to be created
    -- lazily sets new_fonts so the host redraws once it is ready.
    local wanted={}
    -- One font object per (family, weight, slot): a font object only ever
    -- renders one size per frame. Mixing several sizes of one ImFont in a frame
    -- made ReaImGui 0.10 occasionally draw glyphs from the wrong baked size.
    local function font_key(family,bold,slot) return family..(bold and ':bold' or ':regular')..':'..tostring(slot or 0) end
    local function ensure_font(family,bold,slot)
        local key=font_key(family,bold,slot)
        if not fonts[key] then
            fonts[key]=r.ImGui_CreateFont(family,bold and r.ImGui_FontFlags_Bold() or 0)
            r.ImGui_Attach(ctx,fonts[key])
            return fonts[key],true
        end
        return fonts[key],false
    end
    function g.prefetch(slot,family,bold)
        if not family then return end
        wanted[font_key(family,bold and true or false,slot)]={family,bold and true or false,slot}
    end
    function g.flush_fonts()
        for _,w in pairs(wanted) do ensure_font(w[1],w[2],w[3]) end
    end
    g.new_fonts=false
    function g.setfont(slot,family,pixels,style)
        family=family or 'Arial';pixels=math.max(1,pixels or 14)
        local bold=style=='b' or (type(style)=='number' and style&0xFF==98)
        local f,created=ensure_font(family,bold,slot)
        if created then g.new_fonts=true end
        font,size=f,pixels;select_font(font,size)
    end
    function g.measurestr(s) return r.ImGui_CalcTextSize(ctx,tostring(s)) end
    function g.drawstr(s)
        s=tostring(s);emit('text',g.x,g.y,ink,s,font,size)
        g.x=g.x+select(1,g.measurestr(s))
    end
    function g.setcursor(id)
        local fn=id==32644 and r.ImGui_MouseCursor_ResizeEW or id==32645 and r.ImGui_MouseCursor_ResizeNS or r.ImGui_MouseCursor_ResizeAll
        r.ImGui_SetMouseCursor(ctx,fn())
    end
    function g.setimgdim(id,w,h)
        local old=g.images[id]
        if old then r.ImGui_Detach(ctx,old.handle);g.images[id]=nil end
        if w<1 or h<1 then return end
        w,h=math.floor(w),math.floor(h)
        local handle=r.ImGui_CreateImageFromSize(w,h);r.ImGui_Attach(ctx,handle)
        g.images[id]={handle=handle,w=w,h=h,pixels=r.new_array(w*h)}
    end
    function g.blit(id,scale,rotation,sx,sy,sw,sh,dx,dy,dw,dh)
        local image=g.images[id]
        if not image or sw<=0 or sh<=0 or dw<=0 or dh<=0 then return end
        if image.left then
            local width=image.right-image.left+1
            local pixels=image.pixels
            if width~=image.w then
                -- Pack the dirty strip without an offset or full-image pitch.
                -- ReaImGui checks offset + pitch * height against array size,
                -- which exceeds the image array for nonzero column offsets.
                local count=width*image.h
                if not image.upload_capacity or image.upload_capacity<count then
                    image.upload_pixels=r.new_array(count)
                    image.upload_capacity=count
                end
                pixels=image.upload_pixels
                for row=0,image.h-1 do
                    local source=row*image.w+image.left
                    local target=row*width
                    for col=1,width do pixels[target+col]=image.pixels[source+col] end
                end
            end
            r.ImGui_Image_SetPixels_Array(image.handle,image.left,0,width,image.h,pixels)
            image.left,image.right=nil,nil
        end
        emit('image',image.handle,dx,dy,dx+dw,dy+dh,sx/image.w,sy/image.h,(sx+sw)/image.w,(sy+sh)/image.h,ink)
    end
    return g
end
return M
