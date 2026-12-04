-- @noindex
local M = {}
local min,max,sqrt,floor = math.min,math.max,math.sqrt,math.floor
local sin,cos,exp = math.sin,math.cos,math.exp
local CONFIG = {
    count=64, step=1/60, spacing=0.135, cohesion=22, repulsion=290,
    viscosity=4, field=1.8, impulse=58, kernel=0.245, threshold=0.36,
    rest_scale=0.5625, energy_growth=0.30, energy_pull=3.4,
    attack_rate=22, release_rate=4.5, depth_half=2.2,
    resolution=144, lite_resolution=88,
}
function M.new()
    local s={points={}, density={}, palette={}, clock=0, carry=0, fast=0, slow=0, kick=0, bearing=0}
    for i=1,CONFIG.count do
        local angle=i*2.399963
        local radius=CONFIG.spacing*0.53*sqrt(i)
        s.points[i]={x=radius*cos(angle),y=radius*sin(angle),vx=0,vy=0}
    end
    return s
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
    for _,p in ipairs(s.points) do
        local dx,dy=wx-p.x,wy-p.y
        local pull=CONFIG.field*(0.4+CONFIG.energy_pull*s.fast+0.6*cos(t*.83)^2)*exp(-8*(dx*dx+dy*dy))
        local along=p.x*ux+p.y*uy
        local shock=CONFIG.impulse*s.kick*exp(-20*(along-.32)^2)
        p.ax=dx*pull+ux*shock-.48*p.x+.28*sin(4*p.y+t*.48)
        p.ay=dy*pull+uy*shock-.48*p.y+.29*cos(4*p.x-t*.57)
    end
    -- Equal and opposite finite-range forces. Dilute necks lose cohesion as neighbors separate.
    local reach=CONFIG.spacing*2.15
    for i,p in ipairs(s.points) do
        for j=i+1,#s.points do
            local q=s.points[j]
            local dx,dy=q.x-p.x,q.y-p.y
            local d2=dx*dx+dy*dy
            if d2<reach*reach then
                local d=sqrt(max(d2,1e-10))
                local weight=1-d/reach
                local strain=d-CONFIG.spacing
                local force=strain*(strain<0 and CONFIG.repulsion or CONFIG.cohesion)*weight/d
                local fx=dx*force+(q.vx-p.vx)*CONFIG.viscosity*weight
                local fy=dy*force+(q.vy-p.vy)*CONFIG.viscosity*weight
                p.ax,p.ay=p.ax+fx,p.ay+fy
                q.ax,q.ay=q.ax-fx,q.ay-fy
            end
        end
    end
    for _,p in ipairs(s.points) do
        local function advance(x,v,a)
            local wall=x-max(-.72,min(.72,x))
            v=(v+(a-95*wall)*dt)*exp(-1.3*dt)
            local next_x=x+v*dt
            if math.abs(next_x)>.94 then return max(-.94,min(.94,next_x)),0 end
            return next_x,v
        end
        p.x,p.vx=advance(p.x,p.vx,p.ax)
        p.y,p.vy=advance(p.y,p.vy,p.ay)
    end
end

function M.update(s,now,bass,attack,release)
    local elapsed=now-(s.last_update or now)
    s.last_update=now
    if elapsed<0 or elapsed>.35 then s.carry=0; return end
    s.carry=s.carry+elapsed
    while s.carry>=CONFIG.step do
        step(s,1-exp(-max(0,bass)),attack,release)
        s.carry=s.carry-CONFIG.step
    end
end

local function update_palette(s, colors)
    local previous=s.colors
    if previous then
        local same=true
        for i=1,12 do if previous[i]~=colors[i] then same=false break end end
        if same then return end
    end
    s.colors=colors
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
    for i=1,n*n do field[i]=0 end
    local scale=n/2.4
    local h=CONFIG.kernel*scale
    for _,p in ipairs(s.points) do
        local x,y=n/2+p.x*scale,n/2+p.y*scale
        for row=max(0,floor(y-h)),min(n-1,floor(y+h)) do
            local dy=(row+.5-y)/h
            for col=max(0,floor(x-h)),min(n-1,floor(x+h)) do
                local dx=(col+.5-x)/h
                local k=1-dx*dx-dy*dy
                if k>0 then
                    local i=row*n+col+1
                    field[i]=field[i]+k*k*k
                end
            end
        end
    end
    local img=gfx.images[2]
    for i=1,n*n do
        local depth=field[i]-CONFIG.threshold
        if depth<=0 then img.pixels[i]=0 else
            local ink=s.palette[floor(255*depth/(depth+CONFIG.depth_half))]
            img.pixels[i]=(ink & 0xffffff00)|floor((ink & 255)*min(1,depth*h*.85))
        end
    end
    img.left,img.right=0,n-1
    gfx.set(1,1,1,1)
    local width=side*(CONFIG.rest_scale+CONFIG.energy_growth*s.fast)
    gfx.blit(2,1,0,0,0,n,n,cx-width/2,cy-width/2,width,width)
end
return M
