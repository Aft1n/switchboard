local placement=require("./placement")
local function eq(a,b) assert(a==b,tostring(a).." ~= "..tostring(b)) end
local function near(a,b) assert(math.abs(a-b)<1e-9,tostring(a).." ~= "..tostring(b)) end
local root={split="right",ratio=0.2,[1]={pane=7},[2]={split="down",ratio=0.4,[1]={pane=8},[2]={pane=9}}}
eq(placement.first(root,7),8)
eq(placement.share(root,7),0.2)
near(placement.share(root,9),0.8)
eq(placement.share({split="down",ratio=0.4,[1]=root,[2]={pane=10}},7),0.2)
eq(placement.share({split="right",ratio=0.25,[1]={pane=1},[2]={pane=7}},7),0.75)
eq(placement.share({split="right",ratio=0.25,[1]={pane=1},[2]={split="down",ratio=0.5,[1]={pane=8},[2]={pane=9}}},9),0.75)
eq(placement.share({split="down",[1]={pane=1},[2]={split="right",ratio=0.25,[1]={pane=2},[2]={pane=7}}},7),0.75)
local calls=0
local cx={session={layout=function() return {root=root} end},layout={resize=function(_,pane,dir,cells)
 eq(pane,7);eq(dir,"right");calls+=1;root.ratio=math.clamp(root.ratio+cells*0.004,0.1,0.9);return true
end}}
placement.size(cx,1,7,0.28)
assert(math.abs(root.ratio-0.28)<0.000001)
local before=calls
placement.size(cx,1,7,0.28)
eq(calls,before)
local nearRoot={split="right",ratio=0.2005,[1]={pane=7},[2]={pane=8}}
local nearCalls=0
local nearCx={session={layout=function() return {root=nearRoot} end},layout={resize=function()
 nearCalls+=1
end}}
placement.size(nearCx,1,7,0.2)
eq(nearCalls,0)
eq(nearRoot.ratio,0.2005)
local rightRoot={split="right",ratio=0.75,[1]={pane=1},[2]={pane=7}}
local rightCalls=0
local rightSizeCx={session={layout=function() return {root=rightRoot} end},layout={resize=function(_,pane,dir,cells)
 eq(pane,7);eq(dir,"left");rightCalls+=1;rightRoot.ratio=math.clamp(rightRoot.ratio-cells*0.004,0.1,0.9);return true
end}}
placement.size(rightSizeCx,1,7,0.5,"right")
assert(math.abs((1-rightRoot.ratio)-0.5)<0.001)
local beforeRight=rightCalls
placement.size(rightSizeCx,1,7,0.5,"right")
eq(rightCalls,beforeRight)
print("placement specs passed")

local snapshot={}
local restored=false
local failCx={session={layout=function() return {root={pane=8}} end},layout={snapshot=function() return snapshot end,
 park=function() return true end,
 move=function() return false end,
 restore=function(_,value) eq(value,snapshot);restored=true;return true end}}
local ok,err=pcall(placement.wrap,failCx,1,7,{pane=8},0.2)
eq(ok,false);eq(restored,true)
assert(string.find(tostring(err),"layout restored",1,true))
print("layout rollback check passed")

local live={[8]=true,[9]=true}
local mixed={split="right",ratio=0.2,[1]={pane=7},[2]={split="right",ratio=0.5,[1]={pane=8},[2]={pane=9}}}
local retainedCx={session={layout=function() return {root=mixed} end},layout={
 snapshot=function() return {} end,
 park=function(_,pane) assert(pane~=8,"First content pane must stay live");live[pane]=nil;assert(live[8]);return true end,
 unpark=function(_,pane) assert(live[8]);live[pane]=true;return true end,
 move=function() assert(live[8],"Sidebar must never be alone");return true end,
 resize=function() assert(live[8]);return true end,
 restore=function() return true end,
 focus=function() error("Wrap must not focus the sidebar") end,
}}
placement.wrap(retainedCx,1,7,{split="right",ratio=0.5,[1]={pane=8},[2]={pane=9}},0.2)
eq(live[8],true);eq(live[9],true)
print("retained content regression check passed")

local rightLive={[8]=true,[9]=true}
local rightShape={split="right",ratio=0.2,[1]={pane=7},[2]={split="right",ratio=0.5,[1]={pane=8},[2]={pane=9}}}
local rightMoves={}
local rightResizes={}
local rightCx={session={layout=function() return {root=rightShape} end},layout={
 snapshot=function() return {} end,
 park=function(_,pane) assert(pane~=8,"First content pane must stay live");rightLive[pane]=nil;assert(rightLive[8]);return true end,
 unpark=function(_,pane) assert(rightLive[8]);rightLive[pane]=true;return true end,
 move=function(_,target,anchor,dir) assert(rightLive[8],"Sidebar must never be alone");rightMoves[#rightMoves+1]=dir;return true end,
 resize=function(_,pane,dir) assert(rightLive[8]);rightResizes[#rightResizes+1]=dir;return true end,
 restore=function() return true end,
 focus=function() error("Wrap must not focus the sidebar") end,
}}
placement.wrap(rightCx,1,7,{split="right",ratio=0.5,[1]={pane=8},[2]={pane=9}},0.4,"right")
eq(rightLive[8],true);eq(rightLive[9],true)
eq(rightMoves[1],"right")
eq(rightResizes[1],"left")
print("right-side wrap check passed")

-- drag_step: Tern snaps TOL=0.007 against cells of ~0.0055 of the window.
local TOL=0.007
-- One cell of jitter (either direction) is still the same width, so a revisit does not resize.
eq((placement.drag_step(nil,7,1,0.3055,0.3,TOL)),"same")
eq((placement.drag_step(nil,7,1,0.2945,0.3,TOL)),"same")
eq((select(2,placement.drag_step(nil,7,1,0.3055,0.3,TOL))),nil)
-- Just outside the tolerance is a different width, not the same one.
eq((placement.drag_step(nil,7,1,0.3071,0.3,TOL)),"wait")
-- A real drag needs a second agreeing sample; the first only records it.
local action,cand=placement.drag_step(nil,7,1,0.32,0.3,TOL)
eq(action,"wait")
eq(cand.pane,7);eq(cand.tab,1);near(cand.width,0.32)
action,cand=placement.drag_step(cand,7,1,0.3215,0.3,TOL)
eq(action,"commit");eq(cand,nil)
-- A drag still moving (second sample differs by more than TOL/2) keeps waiting with the newer width.
local moving={pane=7,tab=1,width=0.32}
action,cand=placement.drag_step(moving,7,1,0.325,0.3,TOL)
eq(action,"wait");eq(cand.pane,7);near(cand.width,0.325)
action,cand=placement.drag_step(cand,7,1,0.3255,0.3,TOL)
eq(action,"commit");eq(cand,nil)
-- A candidate recorded for another pane never commits for this one.
local foreign={pane=8,tab=1,width=0.32}
action,cand=placement.drag_step(foreign,9,1,0.3205,0.3,TOL)
eq(action,"wait");eq(cand.pane,9);near(cand.width,0.3205)
action,cand2=placement.drag_step(cand,9,1,0.3195,0.3,TOL)
eq(action,"commit");eq(cand2,nil)
-- After "same" the candidate is dropped, so a stale drag cannot commit later.
local stale={pane=7,tab=1,width=0.32}
action,cand=placement.drag_step(stale,7,1,0.301,0.3,TOL)
eq(action,"same");eq(cand,nil)
print("drag sampling checks passed")
return true
