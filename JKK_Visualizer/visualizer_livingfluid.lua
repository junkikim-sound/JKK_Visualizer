-- @noindex
local M = {}
local min,max,sqrt,floor = math.min,math.max,math.sqrt,math.floor
local sin,cos,exp = math.sin,math.cos,math.exp
local CONFIG = {
    count=64, step=1/60, spacing=0.135, cohesion=22, repulsion=290,
    viscosity=4, field=1.8, impulse=58, kernel=0.245, threshold=0.36,
    rest_scale=0.5625, energy_growth=0.30, energy_pull=3.4,
    attack_rate=22, release_rate=4.5, depth_half=2.2,
    resolution=96, lite_resolution=64, raster_extent=2.8, max_substeps=2,

    travel_soft_edge=0.90, travel_hard_edge=1.10, -- half-widths in solver units
    travel_corner_radius=0.34, -- radius of the outer rounded corners
    drift_center_offset=0.44, -- maximum quiet displacement of the spring's center per axis

    enable_idle_drift=true,
    idle_drift_strength=0.24, -- acceleration in solver units/s²
    flow_field_speed=0.57, -- radians/s for the primary wave
    flow_field_scale=1.35, -- radians per solver length unit
    idle_center_attraction=0.32, -- return acceleration per unit of displacement (original: 0.48)

    enable_magnetic_tips=true,
    magnetic_force=7.0, -- peak acceleration in solver units/s² before bass gain
    magnetic_focus=0.22, -- influence radius in solver units
    magnetic_lifetime_min=0.65, magnetic_lifetime_max=2.40, -- seconds
    idle_magnetic_rate=0.23, -- spawn attempts per second without bass
    bass_magnetic_response=1.7, -- increase in force and spawn rate at full bass
    magnetic_max_foci=3,
}
function M.new()
    local s={points={}, density={}, palette={}, clock=0, carry=0, fast=0, slow=0, kick=0, bearing=0}
    for i=1,CONFIG.count do
        local angle=i*2.399963
        local radius=CONFIG.spacing*0.53*sqrt(i)
        s.points[i]={x=radius*cos(angle),y=radius*sin(angle),vx=0,vy=0}
    end
    if CONFIG.enable_magnetic_tips then
        s.tips={}
        s.tip_seed=(os.time()+floor(os.clock()*1e6))%2147483646+1
    end
    return s
end

local function tip_random(s)
    s.tip_seed=s.tip_seed*48271%2147483647
    return s.tip_seed/2147483647
end

local function smooth_unit(x)
    x=max(0,min(1,x))
    return x*x*(3-2*x)
end

-- Distance and outward normal of the rounded box shared by the wall and tips.
local function travel_boundary(x,y,half_width)
    local inset=half_width-CONFIG.travel_corner_radius
    local dx,dy=math.abs(x)-inset,math.abs(y)-inset
    local ox,oy=max(0,dx),max(0,dy)
    local length=sqrt(ox*ox+oy*oy)
    local sx,sy=x<0 and -1 or 1,y<0 and -1 or 1
    if length>0 then
        return length-CONFIG.travel_corner_radius,sx*ox/length,sy*oy/length
    end
    if dx>dy then return dx-CONFIG.travel_corner_radius,sx,0 end
    return dy-CONFIG.travel_corner_radius,0,sy
end

local function apply_magnetic_tips(s,dt)
    local tips=s.tips
    local bass=min(1,0.65*s.fast+0.35*s.slow+0.65*s.kick)
    local gain=1+CONFIG.bass_magnetic_response*bass
    local spawn_rate=CONFIG.idle_magnetic_rate*gain*gain
    if #tips<CONFIG.magnetic_max_foci and tip_random(s)<1-exp(-spawn_rate*dt) then
        local anchor, strength
        -- Sample locally supported surface particles, including those on detached blobs.
        for _=1,10 do
            local p=s.points[1+floor(tip_random(s)*#s.points)]
            local exposure=sqrt(p.inward_x^2+p.inward_y^2)
            local available=p.neighbors>=2 and exposure>0.032*p.neighbors
            available=available and travel_boundary(p.x,p.y,CONFIG.travel_soft_edge)<-0.04
            for _,tip in ipairs(tips) do
                local dx,dy=p.x-tip.anchor.x,p.y-tip.anchor.y
                if dx*dx+dy*dy<CONFIG.magnetic_focus^2 then available=false end
            end
            if available then
                anchor,strength=p,exposure
                break
            end
        end
        if anchor then
            local life=CONFIG.magnetic_lifetime_min+
                (CONFIG.magnetic_lifetime_max-CONFIG.magnetic_lifetime_min)*tip_random(s)
            tips[#tips+1]={
                anchor=anchor, age=0, life=life,
                ux=-anchor.inward_x/strength, uy=-anchor.inward_y/strength,
                bend=(tip_random(s)-0.5)*1.2,
                radius=CONFIG.magnetic_focus*(0.80+0.40*tip_random(s)),
                length=0.14+0.13*tip_random(s),
                strength=0.65+0.35*tip_random(s),
                support=1,
            }
        end
    end
    for i=#tips,1,-1 do
        local tip=tips[i]
        tip.age=tip.age+dt
        if tip.age>=tip.life then
            table.remove(tips,i)
        else
            local p=tip.anchor
            -- Weakly connected particles lose magnetic pull smoothly after separation.
            local support=min(1,p.neighbors/3)
            tip.support=tip.support+(support-tip.support)*(1-exp(-8*dt))
            local attack=min(tip.life*0.36,0.44/(1+bass))
            local release=min(tip.life*0.43,0.48)
            local envelope=smooth_unit(tip.age/attack)*smooth_unit((tip.life-tip.age)/release)
            local bend=tip.bend*sin(tip.age*2)
            local ux,uy=tip.ux*cos(bend)-tip.uy*sin(bend),tip.uy*cos(bend)+tip.ux*sin(bend)
            local length=tip.length*(1+0.45*bass)
            local fx,fy=p.x+ux*length,p.y+uy*length
            local edge=smooth_unit(-travel_boundary(fx,fy,CONFIG.travel_hard_edge-0.07)/0.17)
            local force=CONFIG.magnetic_force*gain*tip.strength*envelope*tip.support*edge
            for _,q in ipairs(s.points) do
                local dx,dy=q.x-p.x,q.y-p.y
                local along,across=dx*ux+dy*uy,dx*uy-dy*ux
                local footprint=(along/tip.radius)^2+(across/(0.63*tip.radius))^2
                local toward_x,toward_y=fx-q.x,fy-q.y
                local falloff=max(0,1-footprint)
                local pull=force*falloff^2/max(length,sqrt(toward_x^2+toward_y^2))
                q.ax,q.ay=q.ax+toward_x*pull,q.ay+toward_y*pull
            end
        end
    end
end

local function step(s,bass,attack,release)
    local dt=CONFIG.step
    s.clock=s.clock+dt
    local t=s.clock
    local rate=bass>s.fast and CONFIG.attack_rate*attack or CONFIG.release_rate*release
    s.fast=s.fast+(bass-s.fast)*(1-exp(-rate*dt))
    s.slow=s.slow+(s.fast-s.slow)*(1-exp(-2*dt))
    local onset=s.fast-s.slow
    if onset>0.075 and not s.latched then
        s.bearing=(s.bearing+2.4+sin(t*1.37))%(2*math.pi)
        s.latched=true
    elseif onset<0.04 then s.latched=false end
    s.kick=max(s.kick*exp(-7*dt),onset)
    local ux,uy=cos(s.bearing),sin(s.bearing)
    local wx,wy=0.47*sin(t*.69+sin(t*.33)),0.49*cos(t*.81+cos(t*.29))
    local center, drift, center_x, center_y=0.48,0,0,0
    local phase=t*CONFIG.flow_field_speed
    if CONFIG.enable_idle_drift then
        local quiet=1-smooth_unit(0.75*s.fast+0.35*s.slow+1.4*s.kick)
        center=center+(CONFIG.idle_center_attraction-center)*quiet
        drift=CONFIG.idle_drift_strength*quiet
        local offset=CONFIG.drift_center_offset*quiet
        center_x=offset*(0.74*sin(phase*0.61)+0.26*cos(phase*0.31))
        center_y=offset*(0.74*cos(phase*0.49)+0.26*sin(phase*0.87))
    end
    for _,p in ipairs(s.points) do
        local dx,dy=wx-p.x,wy-p.y
        local pull=CONFIG.field*(0.4+CONFIG.energy_pull*s.fast+0.6*cos(t*.83)^2)*exp(-8*(dx*dx+dy*dy))
        local along=p.x*ux+p.y*uy
        local shock=CONFIG.impulse*s.kick*exp(-20*(along-.32)^2)
        p.ax=dx*pull+ux*shock-center*(p.x-center_x)+.28*sin(4*p.y+t*.48)
        p.ay=dy*pull+uy*shock-center*(p.y-center_y)+.29*cos(4*p.x-t*.57)
        if CONFIG.enable_idle_drift then
            -- Extend the existing flow with broad waves that vary across detached blobs.
            local x,y=p.x*CONFIG.flow_field_scale,p.y*CONFIG.flow_field_scale
            p.ax=p.ax+drift*(0.68*sin(y+phase)+0.32*cos(x-y-phase*0.61))
            p.ay=p.ay+drift*(0.72*cos(x-phase*0.83)+0.28*sin(x+y+phase*0.47))
        end
        if CONFIG.enable_magnetic_tips then
            p.neighbors,p.inward_x,p.inward_y=0,0,0
        end
    end
    -- Equal and opposite finite-range forces. Dilute necks lose cohesion as neighbors separate.
    local reach=CONFIG.spacing*2.15
    local reach2=reach*reach
    local inv_reach=1/reach
    local spacing=CONFIG.spacing
    local repulsion=CONFIG.repulsion
    local cohesion=CONFIG.cohesion
    local viscosity=CONFIG.viscosity
    local tip_dist2=(spacing*1.55)^2
    local enable_tips=CONFIG.enable_magnetic_tips
    local pts=s.points
    local n_pts=#pts
    for i=1,n_pts-1 do
        local p=pts[i]
        local px,py,pvx,pvy=p.x,p.y,p.vx,p.vy
        local pax,pay=p.ax,p.ay
        for j=i+1,n_pts do
            local q=pts[j]
            local dx=q.x-px
            if dx>-reach and dx<reach then
                local dy=q.y-py
                if dy>-reach and dy<reach then
                    local d2=dx*dx+dy*dy
                    if d2<reach2 then
                        local d=sqrt(d2>1e-10 and d2 or 1e-10)
                        local weight=1-d*inv_reach
                        local strain=d-spacing
                        local force=strain*(strain<0 and repulsion or cohesion)*weight/d
                        local visc=viscosity*weight
                        local fx=dx*force+(q.vx-pvx)*visc
                        local fy=dy*force+(q.vy-pvy)*visc
                        pax,pay=pax+fx,pay+fy
                        q.ax,q.ay=q.ax-fx,q.ay-fy
                        if enable_tips and d2<tip_dist2 then
                            p.neighbors,q.neighbors=p.neighbors+1,q.neighbors+1
                            p.inward_x,p.inward_y=p.inward_x+dx,p.inward_y+dy
                            q.inward_x,q.inward_y=q.inward_x-dx,q.inward_y-dy
                        end
                    end
                end
            end
        end
        p.ax,p.ay=pax,pay
    end
    if CONFIG.enable_magnetic_tips then apply_magnetic_tips(s,dt) end
    local damping=exp(-1.3*dt)
    for _,p in ipairs(s.points) do
        local distance,nx,ny=travel_boundary(p.x,p.y,CONFIG.travel_soft_edge)
        local wall=95*max(0,distance)
        local vx=(p.vx+(p.ax-wall*nx)*dt)*damping
        local vy=(p.vy+(p.ay-wall*ny)*dt)*damping
        local x,y=p.x+vx*dt,p.y+vy*dt
        distance,nx,ny=travel_boundary(x,y,CONFIG.travel_hard_edge)
        if distance>0 then
            x,y=x-distance*nx,y-distance*ny
            local outward=max(0,vx*nx+vy*ny)
            vx,vy=vx-outward*nx,vy-outward*ny
        end
        p.x,p.y,p.vx,p.vy=x,y,vx,vy
    end
end

function M.update(s,now,bass,attack,release)
    local elapsed=now-(s.last_update or now)
    s.last_update=now
    if elapsed<0 or elapsed>.35 then s.carry=0; return end
    local max_carry=CONFIG.step*CONFIG.max_substeps
    s.carry=min(s.carry+elapsed,max_carry)
    local energy=1-exp(-max(0,bass))
    local steps=0
    while s.carry>=CONFIG.step and steps<CONFIG.max_substeps do
        step(s,energy,attack,release)
        s.carry=s.carry-CONFIG.step
        steps=steps+1
    end
end

local function update_palette(s, colors)
    local previous=s.colors
    if previous then
        local same=true
        for i=1,12 do if previous[i]~=colors[i] then same=false break end end
        if same then return end
    else
        previous={}
        s.colors=previous
    end
    for i=1,12 do previous[i]=colors[i] end
    -- Sample the theme colors from the outer layer to the inner layer.
    for i=0,255 do
        local depth=i/255
        local outer=depth<0.5 and 9 or 5
        local inner=outer-4
        local blend=(depth*2)%1
        if i==255 then blend=1 end
        local shade=1-0.45*depth
        local function channel(offset)
            return colors[outer+offset]+(colors[inner+offset]-colors[outer+offset])*blend
        end
        local r=floor(channel(0)*shade*255+0.5)
        local g=floor(channel(1)*shade*255+0.5)
        local b=floor(channel(2)*shade*255+0.5)
        local alpha=floor(channel(3)*255+0.5)
        s.palette[i]=(r<<24)|(g<<16)|(b<<8)|alpha
    end
end

function M.draw(s,gfx,cx,cy,side,now,bass,attack,release,lite,colors)
    M.update(s,now,bass,attack,release)
    if side<1 then return end
    local n=lite and CONFIG.lite_resolution or CONFIG.resolution
    if not gfx.images[2] or gfx.images[2].w~=n then gfx.setimgdim(2,n,n) end
    update_palette(s,colors)
    local field=s.density
    local nn=n*n
    for i=1,nn do field[i]=0 end
    local half_n=n*0.5
    local scale=n/CONFIG.raster_extent
    local h=CONFIG.kernel*scale
    local inv_h=1/h
    local pts=s.points
    for idx=1,#pts do
        local p=pts[idx]
        local x,y=half_n+p.x*scale,half_n+p.y*scale
        local r0=max(0,floor(y-h))
        local r1=min(n-1,floor(y+h))
        for row=r0,r1 do
            local dy=(row+0.5-y)*inv_h
            local dy2=dy*dy
            if dy2<1 then
                local span=sqrt(1-dy2)*h
                local c0=max(0,floor(x-span))
                local c1=min(n-1,floor(x+span))
                local base=row*n+1
                local rem=1-dy2
                for col=c0,c1 do
                    local dx=(col+0.5-x)*inv_h
                    local k=rem-dx*dx
                    if k>0 then
                        local i=base+col
                        field[i]=field[i]+k*k*k
                    end
                end
            end
        end
    end
    local img=gfx.images[2]
    local pixels=img.pixels
    local palette=s.palette
    local threshold=CONFIG.threshold
    local depth_half=CONFIG.depth_half
    local alpha_mul=h*0.85
    for i=1,nn do
        local depth=field[i]-threshold
        if depth<=0 then
            pixels[i]=0
        else
            local ink=palette[floor(255*depth/(depth+depth_half))]
            local a_factor=depth*alpha_mul
            if a_factor>1 then a_factor=1 end
            pixels[i]=(ink & 0xffffff00)|floor((ink & 255)*a_factor)
        end
    end
    img.left,img.right=0,n-1
    img.left2,img.right2=nil,nil
    gfx.set(1,1,1,1)
    -- Pad the texture for wider travel while retaining the same screen units per particle.
    local width=side*(CONFIG.rest_scale+CONFIG.energy_growth*s.fast)*CONFIG.raster_extent/2.4
    gfx.blit(2,1,0,0,0,n,n,cx-width/2,cy-width/2,width,width)
end
return M
