local M={}
local owner=require("./sidebar_owner")

function M.first(node,skip)
 if not node then return nil end
 if node.pane then return if node.pane~=skip then node.pane else nil end
 return M.first(node[1],skip) or M.first(node[2],skip)
end

local function contains(node,pane)
 if not node then return false end
 if node.pane then return node.pane==pane end
 return contains(node[1],pane) or contains(node[2],pane)
end

function M.share(node,pane)
 if not node then return nil end
 if node.pane then return if node.pane==pane then 1 else nil end
 if node.split=="right" then
  local part=M.share(node[1],pane)
  if part then return part*(node.ratio or 0.5) end
  part=M.share(node[2],pane)
  return part and part*(1-(node.ratio or 0.5))
 end
 return M.share(if contains(node[1],pane) then node[1] else node[2],pane)
end

-- Tern's cell size differs between hidden and shown tabs. Measure the change
-- in native ratio after each synchronous step, rather than starting a later
-- process or timer that visibly resizes the pane after navigation.
function M.size(cx,tab,pane,want,side)
 local shape=cx.session:layout(tab)
 local current=shape and M.share(shape.root,pane)
 if not current then return end
 -- A right-side pane is the split's second child, so its divider is its left edge.
 local dir=if side=="right" then "left" else "right"
 local cells=(want-current)*180
 for _=1,8 do
  if math.abs(want-current)<0.001 or math.abs(cells)<0.000001 then break end
  cx.layout:resize(pane,dir,cells)
  local nextShape=cx.session:layout(tab)
  local after=nextShape and M.share(nextShape.root,pane)
  if not after or after==current then break end
  cells=(want-after)*cells/(after-current)
  current=after
 end
end

-- One sample of the focused sidebar's width. `seen` is the width last set or accepted, `cand` the earlier
-- sample that differed ({pane,tab,width}). A change within `tol` is the same width (Tern resizes in
-- whole cells); a different one counts as a drag once a second sample agrees, so a drag in progress is
-- not saved at every step. Returns "same", "wait" or "commit", and the candidate to keep.
function M.drag_step(cand,pane,tab,width,seen,tol)
 if math.abs(width-seen)<=tol then return "same",nil end
 if cand and cand.pane==pane and math.abs(cand.width-width)<=tol/2 then return "commit",nil end
 return "wait",{pane=pane,tab=tab,width=width}
end

local function ratioAt(node,pane)
 if not node or node.pane then return nil end
 if node[1].pane==pane then return node.ratio or 0.5 end
 if node.split=="right" and node[2].pane==pane then return 1-(node.ratio or 0.5) end
 return ratioAt(node[1],pane) or ratioAt(node[2],pane)
end

local function ratioTo(cx,tab,pane,dir,want)
 local r=ratioAt(cx.session:layout(tab).root,pane)
 local step=r and (want-r)*180 or 0
 for _=1,8 do
  if not r or math.abs(want-r)<0.000001 or math.abs(step)<0.000001 then break end
  cx.layout:resize(pane,dir,step)
  local after=ratioAt(cx.session:layout(tab).root,pane)
  if not after or after==r then break end
  step=(want-after)*step/(after-r)
  r=after
 end
end

-- The SDK inserts beside a leaf, not a whole subtree. Retile the existing
-- live panes in one callback to wrap the original tree in a real root split.
-- No programs are closed or relaunched; original content ratios are replayed.
function M.wrap(cx,tab,pane,tree,want,side)
 local snapshot=cx.layout:snapshot()
 local ok,err=pcall(function()
 local retained=M.first(tree)
 local function park(node)
  if node.pane then
   if node.pane~=retained then assert(cx.layout:park(node.pane),"Could not retain content pane") end
  else park(node[1]); park(node[2]) end
 end
 park(tree)
 local shape=cx.session:layout(tab)
 local right=side=="right"
 if right then
  if not (shape.root.split=="right" and shape.root[1].pane==retained and shape.root[2].pane==pane) then
   assert(cx.layout:move(pane,retained,"right",{focus=false}),"Could not place sidebar")
  end
 else
  if not (shape.root.split=="right" and shape.root[1].pane==pane and shape.root[2].pane==retained) then
   assert(cx.layout:move(pane,retained,"left",{focus=false}),"Could not place sidebar")
  end
 end
 local function seed(node,anchor,dir)
  local first=M.first(node)
  assert(cx.layout:unpark(first,{focus=false}),"Could not restore content pane")
  assert(cx.layout:move(first,anchor,dir,{focus=false}),"Could not place content pane")
  return first
 end
 local function expand(node)
  if node.pane then return end
  local first=M.first(node[1])
  local dir=if node.split=="right" then "right" else "down"
  seed(node[2],first,dir)
  ratioTo(cx,tab,first,dir,node.ratio or 0.5)
  expand(node[1]); expand(node[2])
 end
 ratioTo(cx,tab,pane,if right then "left" else "right",want)
 expand(tree) end)
 if not ok then
  local restored,why=cx.layout:restore(snapshot)
  error(tostring(err) .. (if restored then " (layout restored)" else " (restore failed: " .. tostring(why) .. ")"))
 end
end

M.owner=owner

return M
