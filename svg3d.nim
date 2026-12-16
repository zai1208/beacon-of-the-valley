import std/[math, random, strutils]
when defined(noRaylib):
  type
    Vector3* = object
      x*, y*, z*: float32
    Color* = object
      r*, g*, b*, a*: uint8
else:
  import raylib

proc cCalloc(nmemb, size: csize_t): pointer {.importc: "calloc", header: "<stdlib.h>".}

type
  Svg3dOp* = enum
    OpEnd = 0
    OpBox = 1           # pos(3), size(3), colorId(1)
    OpCylinder = 2      # pos(3), radius(1), height(1), baseSegs(1), colorId(1)
    OpCone = 3          # pos(3), radius(1), height(1), baseSegs(1), colorId(1)
    OpMirrorX = 4       # next opcode is mirrored across X = 0
    OpRingArray = 5     # center(3), radius(1), count(1), followed by 1 child primitive
    OpScatterBricks = 6 # center(3), radius(1), height(1), count(1), seed(1), colorId(1)
    OpMirrorZ = 7       # next opcode is mirrored across Z = 0
    OpDome = 8          # pos(3), radius(1), height(1), baseSegs(1), colorId(1)
    OpArch = 9          # pos(3), width(1), height(1), depth(1), thick(1), baseSegs(1), colorId(1)
    OpWedge = 10        # pos(3), size(3), dir(1: 0=+X,1=-X,2=+Z,3=-Z), colorId(1)
    OpFrustum = 11      # pos(3), rBot(1), rTop(1), height(1), baseSegs(1), colorId(1)
    OpStairs = 12       # pos(3), size(3), steps(1), dir(1: 0=+X,1=-X,2=+Z,3=-Z), colorId(1)
    OpRotY = 13         # angleDeg(i16: 0.01 deg), followed by 1 child primitive
    OpRadialArray = 14  # center(3), radius(1), count(1), followed by 1 child primitive (rotated radially)
    OpWing = 15         # rootPos(3), span(1), chordRoot(1), chordTip(1), thickRoot(1), thickTip(1), sweep(i16), dihedral(i16), colorId(1)
    OpMaterial = 16     # materialId(1): every primitive after this belongs to that material (state op, top level only)
    OpJoint = 17
    OpRotX = 18         # angleDeg(i16): rotates child op around X (wraps primitive offset & vertices)
    OpSphere = 20       # centre(3), radiusXZ(1), radiusY(1), baseSegs(1), colorId(1)  (pos is the CENTRE, unlike dome/cylinder)
    OpRotZ = 19         # angleDeg(i16): rotates child op around Z (wraps primitive offset & vertices)        # nameLen(1), name(N), pivot(3), parentLen(1), parent(M): top-level rigid bone group

when not defined(noRaylib):
  type RawMesh = object
      vertexCount: int32
      triangleCount: int32
      vertices: ptr UncheckedArray[Vector3]
      texcoords: pointer
      texcoords2: pointer
      normals: ptr UncheckedArray[Vector3]
      tangents: pointer
      colors: ptr UncheckedArray[Color]
      indices: pointer
      animVertices: pointer
      animNormals: pointer
      boneIds: pointer
      boneWeights: pointer
      boneMatrices: pointer
      boneCount: int32
      vaoId: uint32
      vboId: ptr uint32

const ColorInline* = 255'u8   # colour byte 0xFF = "inline RGBA follows" (palette ids are 0..254)

type
  ColorRef* = object
    ## Either a palette index, or an inline RGBA colour (written as 0xFF + r,g,b,a).
    isInline*: bool
    id*: uint8
    rgba*: array[4, uint8]

proc paletteColor*(id: uint8): ColorRef =
  ColorRef(isInline: false, id: id)

proc rgbaColor*(r, g, b: uint8, a: uint8 = 255'u8): ColorRef =
  ColorRef(isInline: true, rgba: [r, g, b, a])

# Keeps existing call sites like emitBox(pos, size, 3) compiling unchanged.
converter toColorRef*(id: uint8): ColorRef = paletteColor(id)
converter toColorRef*(id: int): ColorRef = paletteColor(id.uint8)

proc parseColorToken*(tok: string): ColorRef =
  ## Colour field of the text format:
  ##   1-2 characters  -> decimal palette id        ("3", "12")
  ##   3+ characters   -> hex colour, optional 0x   ("f80", "f80c", "ff8800", "ff8800cc", "0xff8800")
  ## Hex lengths: 3 = RGB, 4 = RGBA (nibbles doubled), 6 = RRGGBB, 8 = RRGGBBAA.
  if tok.len <= 2:
    var id: int
    try: id = parseInt(tok)
    except ValueError:
      raise newException(ValueError, "Bad colour '" & tok & "': palette ids are decimal; hex colours need 3+ digits (e.g. 0" & tok & " or ff8800)")
    if id < 0 or id >= ColorInline.int:
      raise newException(ValueError, "Palette id out of range (0.." & $(ColorInline.int - 1) & "): " & tok)
    return paletteColor(id.uint8)
  var h = tok
  if h.len > 2 and h[0] == '0' and (h[1] == 'x' or h[1] == 'X'): h = h[2 .. ^1]
  for ch in h:
    if ch notin HexDigits:
      raise newException(ValueError, "Bad hex colour: " & tok)
  template nib(i: int): uint8 = uint8(parseHexInt($h[i]))
  template byt(i: int): uint8 = uint8(parseHexInt(h[i .. i + 1]))
  case h.len
  of 3: rgbaColor(nib(0) * 17, nib(1) * 17, nib(2) * 17)
  of 4: rgbaColor(nib(0) * 17, nib(1) * 17, nib(2) * 17, nib(3) * 17)
  of 6: rgbaColor(byt(0), byt(2), byt(4))
  of 8: rgbaColor(byt(0), byt(2), byt(4), byt(6))
  else: raise newException(ValueError, "Hex colour must be 3, 4, 6 or 8 digits: " & tok)

# Colour field (every op that ends in colorId): 1 byte palette id (0..254), or 0xFF + r,g,b,a (inline hex colour).
# --- Binary Writer Helpers ---
proc emitI16*(buf: var seq[uint8], val: float32) {.noinline.} =
  let q = int16(clamp(round(val * 100.0'f32), -32767.0'f32, 32767.0'f32))
  buf.add(uint8(q and 0xFF))
  buf.add(uint8((q shr 8) and 0xFF))

proc emitU16*(buf: var seq[uint8], val: float32) {.noinline.} =
  let q = uint16(clamp(round(val * 100.0'f32), 0.0'f32, 65535.0'f32))
  buf.add(uint8(q and 0xFF))
  buf.add(uint8((q shr 8) and 0xFF))

proc emitVec3*(buf: var seq[uint8], v: Vector3) {.noinline.} =
  buf.emitI16(v.x); buf.emitI16(v.y); buf.emitI16(v.z)

proc emitColor*(buf: var seq[uint8], c: ColorRef) =
  if c.isInline:
    buf.add(ColorInline)
    for b in c.rgba: buf.add(b)
  else:
    buf.add(c.id)

proc emitBox*(buf: var seq[uint8], pos, size: Vector3, colId: ColorRef) =
  buf.add(OpBox.uint8); buf.emitVec3(pos); buf.emitVec3(size); buf.emitColor(colId)

proc emitCylinder*(buf: var seq[uint8], pos: Vector3, rad, h: float32, segs: uint8, colId: ColorRef) =
  buf.add(OpCylinder.uint8); buf.emitVec3(pos); buf.emitU16(rad); buf.emitU16(h); buf.add(segs); buf.emitColor(colId)

proc emitCone*(buf: var seq[uint8], pos: Vector3, rad, h: float32, segs: uint8, colId: ColorRef) =
  buf.add(OpCone.uint8); buf.emitVec3(pos); buf.emitU16(rad); buf.emitU16(h); buf.add(segs); buf.emitColor(colId)

proc emitDome*(buf: var seq[uint8], pos: Vector3, rad, h: float32, segs: uint8, colId: ColorRef) =
  buf.add(OpDome.uint8); buf.emitVec3(pos); buf.emitU16(rad); buf.emitU16(h); buf.add(segs); buf.emitColor(colId)

proc emitSphere*(buf: var seq[uint8], pos: Vector3, rad, radY: float32, segs: uint8, colId: ColorRef) =
  buf.add(OpSphere.uint8); buf.emitVec3(pos); buf.emitU16(rad); buf.emitU16(radY); buf.add(segs); buf.emitColor(colId)

proc emitArch*(buf: var seq[uint8], pos: Vector3, w, h, d, thick: float32, segs: uint8, colId: ColorRef) =
  buf.add(OpArch.uint8); buf.emitVec3(pos); buf.emitU16(w); buf.emitU16(h); buf.emitU16(d); buf.emitU16(thick); buf.add(segs); buf.emitColor(colId)

proc emitWedge*(buf: var seq[uint8], pos, size: Vector3, dir: uint8, colId: ColorRef) =
  buf.add(OpWedge.uint8); buf.emitVec3(pos); buf.emitVec3(size); buf.add(dir); buf.emitColor(colId)

proc emitFrustum*(buf: var seq[uint8], pos: Vector3, rBot, rTop, h: float32, segs: uint8, colId: ColorRef) =
  buf.add(OpFrustum.uint8); buf.emitVec3(pos); buf.emitU16(rBot); buf.emitU16(rTop); buf.emitU16(h); buf.add(segs); buf.emitColor(colId)

proc emitStairs*(buf: var seq[uint8], pos, size: Vector3, steps, dir: uint8, colId: ColorRef) =
  buf.add(OpStairs.uint8); buf.emitVec3(pos); buf.emitVec3(size); buf.add(steps); buf.add(dir); buf.emitColor(colId)

proc emitWing*(buf: var seq[uint8], rootPos: Vector3, span, chordRoot, chordTip, thickRoot, thickTip, sweep, dihedral: float32, colId: ColorRef) =
  buf.add(OpWing.uint8)
  buf.emitVec3(rootPos)
  buf.emitU16(span)
  buf.emitU16(chordRoot)
  buf.emitU16(chordTip)
  buf.emitU16(thickRoot)
  buf.emitU16(thickTip)
  buf.emitI16(sweep)
  buf.emitI16(dihedral)
  buf.emitColor(colId)

proc emitMaterial*(buf: var seq[uint8], id: uint8) = buf.add(OpMaterial.uint8); buf.add(id)

proc emitJoint*(buf: var seq[uint8], name: string, pivot: Vector3, parent = "") =
  buf.add(OpJoint.uint8)
  buf.add(min(255, name.len).uint8)
  for i in 0 ..< min(255, name.len): buf.add(name[i].uint8)
  buf.emitVec3(pivot)
  buf.add(min(255, parent.len).uint8)
  for i in 0 ..< min(255, parent.len): buf.add(parent[i].uint8)

proc emitMirrorX*(buf: var seq[uint8]) = buf.add(OpMirrorX.uint8)
proc emitMirrorZ*(buf: var seq[uint8]) = buf.add(OpMirrorZ.uint8)
proc emitRotY*(buf: var seq[uint8], deg: float32) = buf.add(OpRotY.uint8); buf.emitI16(deg)
proc emitRotX*(buf: var seq[uint8], deg: float32) = buf.add(OpRotX.uint8); buf.emitI16(deg)
proc emitRotZ*(buf: var seq[uint8], deg: float32) = buf.add(OpRotZ.uint8); buf.emitI16(deg)

proc emitRingArray*(buf: var seq[uint8], center: Vector3, rad: float32, count: uint8) =
  buf.add(OpRingArray.uint8); buf.emitVec3(center); buf.emitU16(rad); buf.add(count)

proc emitRadialArray*(buf: var seq[uint8], center: Vector3, rad: float32, count: uint8) =
  buf.add(OpRadialArray.uint8); buf.emitVec3(center); buf.emitU16(rad); buf.add(count)

proc emitScatterBricks*(buf: var seq[uint8], center: Vector3, rad, h: float32, count, seed: uint8, colId: ColorRef) =
  buf.add(OpScatterBricks.uint8); buf.emitVec3(center); buf.emitU16(rad); buf.emitU16(h); buf.add(count); buf.add(seed); buf.emitColor(colId)

# --- Compact Out-of-Line Geometry Helpers ---
proc pushTri(verts, norms: var seq[Vector3], cols: var seq[Color], a, b, c: Vector3, col: Color) {.noinline.} =
  let u = Vector3(x: b.x - a.x, y: b.y - a.y, z: b.z - a.z)
  let v = Vector3(x: c.x - a.x, y: c.y - a.y, z: c.z - a.z)
  var n = Vector3(x: u.y * v.z - u.z * v.y, y: u.z * v.x - u.x * v.z, z: u.x * v.y - u.y * v.x)
  let l = sqrt(n.x * n.x + n.y * n.y + n.z * n.z)
  if l > 0.00001'f32:
    n.x /= l; n.y /= l; n.z /= l
  verts.add(a); verts.add(b); verts.add(c)
  norms.add(n); norms.add(n); norms.add(n)
  cols.add(col); cols.add(col); cols.add(col)

proc pushQuad(verts, norms: var seq[Vector3], cols: var seq[Color], a, b, c, d: Vector3, col: Color) {.noinline.} =
  pushTri(verts, norms, cols, a, b, c, col)
  pushTri(verts, norms, cols, a, c, d, col)

proc pushTriSmooth(verts, norms: var seq[Vector3], cols: var seq[Color], a, b, c, na, nb, nc: Vector3, col: Color) {.noinline.} =
  verts.add(a); verts.add(b); verts.add(c)
  norms.add(na); norms.add(nb); norms.add(nc)
  cols.add(col); cols.add(col); cols.add(col)

proc rotateVertsY(verts, norms: var seq[Vector3], startIdx: int, pivot: Vector3, radAngle: float32) {.noinline.} =
  let c = cos(radAngle); let s = sin(radAngle)
  for i in startIdx ..< verts.len:
    let dx = verts[i].x - pivot.x
    let dz = verts[i].z - pivot.z
    verts[i].x = pivot.x + dx * c + dz * s
    verts[i].z = pivot.z - dx * s + dz * c
    let nx = norms[i].x; let nz = norms[i].z
    norms[i].x = nx * c + nz * s
    norms[i].z = -nx * s + nz * c

proc addBoxGeom(verts, norms: var seq[Vector3], cols: var seq[Color], pos, size: Vector3, col: Color) {.noinline.} =
  let hx = size.x * 0.5'f32; let hy = size.y * 0.5'f32; let hz = size.z * 0.5'f32
  let p000 = Vector3(x: pos.x - hx, y: pos.y - hy, z: pos.z - hz)
  let p100 = Vector3(x: pos.x + hx, y: pos.y - hy, z: pos.z - hz)
  let p110 = Vector3(x: pos.x + hx, y: pos.y + hy, z: pos.z - hz)
  let p010 = Vector3(x: pos.x - hx, y: pos.y + hy, z: pos.z - hz)
  let p001 = Vector3(x: pos.x - hx, y: pos.y - hy, z: pos.z + hz)
  let p101 = Vector3(x: pos.x + hx, y: pos.y - hy, z: pos.z + hz)
  let p111 = Vector3(x: pos.x + hx, y: pos.y + hy, z: pos.z + hz)
  let p011 = Vector3(x: pos.x - hx, y: pos.y + hy, z: pos.z + hz)
  pushQuad(verts, norms, cols, p001, p101, p111, p011, col)
  pushQuad(verts, norms, cols, p100, p000, p010, p110, col)
  pushQuad(verts, norms, cols, p000, p001, p011, p010, col)
  pushQuad(verts, norms, cols, p101, p100, p110, p111, col)
  pushQuad(verts, norms, cols, p011, p111, p110, p010, col)
  pushQuad(verts, norms, cols, p000, p100, p101, p001, col)

proc addCylGeom(verts, norms: var seq[Vector3], cols: var seq[Color], pos: Vector3, rTop, rBot, h: float32, segs: int, col: Color, capBottom = true) {.noinline.} =
  let y0 = pos.y; let y1 = pos.y + h
  let dr = rBot - rTop
  let slantLen = sqrt(h * h + dr * dr)
  let ny = if slantLen > 0.00001'f32: dr / slantLen else: 0.0'f32
  let nr = if slantLen > 0.00001'f32: h / slantLen else: 1.0'f32

  for i in 0 ..< segs:
    let a0 = (i.float32 / segs.float32) * TAU
    let a1 = ((i + 1).float32 / segs.float32) * TAU
    let c0 = cos(a0); let s0 = sin(a0)
    let c1 = cos(a1); let s1 = sin(a1)

    let b0 = Vector3(x: pos.x + c0 * rBot, y: y0, z: pos.z + s0 * rBot)
    let b1 = Vector3(x: pos.x + c1 * rBot, y: y0, z: pos.z + s1 * rBot)
    let t0 = Vector3(x: pos.x + c0 * rTop, y: y1, z: pos.z + s0 * rTop)
    let t1 = Vector3(x: pos.x + c1 * rTop, y: y1, z: pos.z + s1 * rTop)

    let n0 = Vector3(x: c0 * nr, y: ny, z: s0 * nr)
    let n1 = Vector3(x: c1 * nr, y: ny, z: s1 * nr)
    pushTriSmooth(verts, norms, cols, b0, t0, t1, n0, n0, n1, col)
    pushTriSmooth(verts, norms, cols, b0, t1, b1, n0, n1, n1, col)

    if rTop > 0.001'f32:
      pushTri(verts, norms, cols, Vector3(x: pos.x, y: y1, z: pos.z), t1, t0, col)
    if capBottom and rBot > 0.001'f32:
      pushTri(verts, norms, cols, Vector3(x: pos.x, y: y0, z: pos.z), b0, b1, col)

proc addDomeGeom(verts, norms: var seq[Vector3], cols: var seq[Color], pos: Vector3, rad, h: float32, segs: int, col: Color) {.noinline.} =
  let rings = max(4, segs div 2)
  for r in 0 ..< rings:
    let phi0 = (r.float32 / rings.float32) * (PI * 0.5'f32)
    let phi1 = ((r + 1).float32 / rings.float32) * (PI * 0.5'f32)
    let y0 = pos.y + sin(phi0) * h
    let ringH = (sin(phi1) - sin(phi0)) * h
    let rBot = cos(phi0) * rad
    let rTop = if r == rings - 1: 0.0'f32 else: cos(phi1) * rad
    addCylGeom(verts, norms, cols, Vector3(x: pos.x, y: y0, z: pos.z), rTop, rBot, ringH, segs, col, r == 0)

proc addSphereGeom(verts, norms: var seq[Vector3], cols: var seq[Color], c: Vector3, rad, radY: float32, segs: int, col: Color) {.noinline.} =
  ## UV sphere / ellipsoid centred on `c` (radius `rad` in X/Z, `radY` in Y) with true smooth normals.
  let rings = max(4, segs div 2)
  let ir2 = 1.0'f32 / (rad * rad)
  let iy2 = 1.0'f32 / (radY * radY)
  proc nrm(dx, dy, dz: float32): Vector3 =
    let nx = dx * ir2; let ny = dy * iy2; let nz = dz * ir2
    let l = sqrt(nx * nx + ny * ny + nz * nz)
    if l > 0.000001'f32: Vector3(x: nx / l, y: ny / l, z: nz / l) else: Vector3(x: 0, y: 1, z: 0)
  for r in 0 ..< rings:
    let p0 = -PI * 0.5'f32 + (r.float32 / rings.float32) * PI
    let p1 = -PI * 0.5'f32 + ((r + 1).float32 / rings.float32) * PI
    let y0 = sin(p0) * radY; let y1 = sin(p1) * radY
    let r0 = cos(p0) * rad;  let r1 = cos(p1) * rad
    for i in 0 ..< segs:
      let a0 = (i.float32 / segs.float32) * TAU
      let a1 = ((i + 1).float32 / segs.float32) * TAU
      let c0 = cos(a0); let s0 = sin(a0); let c1 = cos(a1); let s1 = sin(a1)
      let b0 = Vector3(x: c.x + c0 * r0, y: c.y + y0, z: c.z + s0 * r0)
      let b1 = Vector3(x: c.x + c1 * r0, y: c.y + y0, z: c.z + s1 * r0)
      let t0 = Vector3(x: c.x + c0 * r1, y: c.y + y1, z: c.z + s0 * r1)
      let t1 = Vector3(x: c.x + c1 * r1, y: c.y + y1, z: c.z + s1 * r1)
      let nb0 = nrm(c0 * r0, y0, s0 * r0); let nb1 = nrm(c1 * r0, y0, s1 * r0)
      let nt0 = nrm(c0 * r1, y1, s0 * r1); let nt1 = nrm(c1 * r1, y1, s1 * r1)
      if r1 > 0.0001'f32:   # skip the degenerate triangle at the top pole
        pushTriSmooth(verts, norms, cols, b0, t0, t1, nb0, nt0, nt1, col)
      if r0 > 0.0001'f32:   # skip the degenerate triangle at the bottom pole
        pushTriSmooth(verts, norms, cols, b0, t1, b1, nb0, nt1, nb1, col)

proc addArchGeom(verts, norms: var seq[Vector3], cols: var seq[Color], pos: Vector3, w, h, d, thick: float32, segs: int, col: Color) {.noinline.} =
  let rOuter = w * 0.5'f32
  let rInner = max(0.05'f32, rOuter - thick)
  let yScale = h / max(0.05'f32, rOuter)
  let hz = d * 0.5'f32
  for i in 0 ..< segs:
    let a0 = PI * (1.0'f32 - i.float32 / segs.float32)
    let a1 = PI * (1.0'f32 - (i + 1).float32 / segs.float32)
    let c0 = cos(a0); let s0 = sin(a0); let c1 = cos(a1); let s1 = sin(a1)
    let ox0 = pos.x + c0 * rOuter; let oy0 = pos.y + s0 * rOuter * yScale
    let ox1 = pos.x + c1 * rOuter; let oy1 = pos.y + s1 * rOuter * yScale
    let ix0 = pos.x + c0 * rInner; let iy0 = pos.y + s0 * rInner * yScale
    let ix1 = pos.x + c1 * rInner; let iy1 = pos.y + s1 * rInner * yScale

    let fo0 = Vector3(x: ox0, y: oy0, z: pos.z + hz); let fo1 = Vector3(x: ox1, y: oy1, z: pos.z + hz)
    let fi0 = Vector3(x: ix0, y: iy0, z: pos.z + hz); let fi1 = Vector3(x: ix1, y: iy1, z: pos.z + hz)
    let bo0 = Vector3(x: ox0, y: oy0, z: pos.z - hz); let bo1 = Vector3(x: ox1, y: oy1, z: pos.z - hz)
    let bi0 = Vector3(x: ix0, y: iy0, z: pos.z - hz); let bi1 = Vector3(x: ix1, y: iy1, z: pos.z - hz)

    pushQuad(verts, norms, cols, fo0, fi0, fi1, fo1, col)
    pushQuad(verts, norms, cols, bi0, bo0, bo1, bi1, col)
    pushQuad(verts, norms, cols, bo0, fo0, fo1, bo1, col)
    pushQuad(verts, norms, cols, fi0, bi0, bi1, fi1, col)

  let l0 = Vector3(x: pos.x - rOuter, y: pos.y, z: pos.z + hz); let l1 = Vector3(x: pos.x - rOuter, y: pos.y, z: pos.z - hz)
  let l2 = Vector3(x: pos.x - rInner, y: pos.y, z: pos.z - hz); let l3 = Vector3(x: pos.x - rInner, y: pos.y, z: pos.z + hz)
  pushQuad(verts, norms, cols, l0, l1, l2, l3, col)
  let r0 = Vector3(x: pos.x + rInner, y: pos.y, z: pos.z + hz); let r1 = Vector3(x: pos.x + rInner, y: pos.y, z: pos.z - hz)
  let r2 = Vector3(x: pos.x + rOuter, y: pos.y, z: pos.z - hz); let r3 = Vector3(x: pos.x + rOuter, y: pos.y, z: pos.z + hz)
  pushQuad(verts, norms, cols, r0, r1, r2, r3, col)

proc addWedgeGeom(verts, norms: var seq[Vector3], cols: var seq[Color], pos, size: Vector3, dir: uint8, col: Color) {.noinline.} =
  let hx = size.x * 0.5'f32; let hy = size.y * 0.5'f32; let hz = size.z * 0.5'f32
  let b00 = Vector3(x: pos.x - hx, y: pos.y - hy, z: pos.z - hz)
  let b10 = Vector3(x: pos.x + hx, y: pos.y - hy, z: pos.z - hz)
  let b11 = Vector3(x: pos.x + hx, y: pos.y - hy, z: pos.z + hz)
  let b01 = Vector3(x: pos.x - hx, y: pos.y - hy, z: pos.z + hz)

  var t00 = b00; var t10 = b10; var t11 = b11; var t01 = b01
  case dir mod 4
  of 0: t10.y = pos.y + hy; t11.y = pos.y + hy
  of 1: t00.y = pos.y + hy; t01.y = pos.y + hy
  of 2: t01.y = pos.y + hy; t11.y = pos.y + hy
  else: t00.y = pos.y + hy; t10.y = pos.y + hy

  pushQuad(verts, norms, cols, b00, b10, b11, b01, col)
  pushQuad(verts, norms, cols, t01, t11, t10, t00, col)
  pushQuad(verts, norms, cols, b01, b11, t11, t01, col)
  pushQuad(verts, norms, cols, b10, b00, t00, t10, col)
  pushQuad(verts, norms, cols, b00, b01, t01, t00, col)
  pushQuad(verts, norms, cols, b11, b10, t10, t11, col)

proc addStairsGeom(verts, norms: var seq[Vector3], cols: var seq[Color], pos, size: Vector3, steps: int, dir: uint8, col: Color) {.noinline.} =
  let n = max(1, steps)
  let stepH = size.y / n.float32
  for i in 0 ..< n:
    let hCur = stepH * (i + 1).float32
    let yCur = (pos.y - size.y * 0.5'f32) + hCur * 0.5'f32
    let frac = (i.float32 + 0.5'f32) / n.float32 - 0.5'f32
    var sPos = pos; var sSize = size
    case dir mod 4
    of 0: sPos.x += frac * size.x; sSize.x /= n.float32
    of 1: sPos.x -= frac * size.x; sSize.x /= n.float32
    of 2: sPos.z += frac * size.z; sSize.z /= n.float32
    else: sPos.z -= frac * size.z; sSize.z /= n.float32
    sPos.y = yCur; sSize.y = hCur
    addBoxGeom(verts, norms, cols, sPos, sSize, col)

proc addWingGeom(verts, norms: var seq[Vector3], cols: var seq[Color], rootPos: Vector3, span, chordRoot, chordTip, thickRoot, thickTip, sweep, dihedral: float32, mirrorX: bool, col: Color) {.noinline.} =
  let dirX = if mirrorX: -1.0'f32 else: 1.0'f32
  let x0 = rootPos.x
  let x1 = rootPos.x + dirX * span

  let rHz = chordRoot * 0.5'f32
  let rHy = thickRoot * 0.5'f32
  let tHz = chordTip * 0.5'f32
  let tHy = thickTip * 0.5'f32

  let y0 = rootPos.y
  let y1 = rootPos.y + dihedral
  let z0 = rootPos.z
  let z1 = rootPos.z + sweep

  # Root quad corners (x0)
  let rFL = Vector3(x: x0, y: y0 - rHy, z: z0 + rHz) # front-bottom
  let rFU = Vector3(x: x0, y: y0 + rHy, z: z0 + rHz) # front-top
  let rBL = Vector3(x: x0, y: y0 - rHy, z: z0 - rHz) # back-bottom
  let rBU = Vector3(x: x0, y: y0 + rHy, z: z0 - rHz) # back-top

  # Tip quad corners (x1)
  let tFL = Vector3(x: x1, y: y1 - tHy, z: z1 + tHz)
  let tFU = Vector3(x: x1, y: y1 + tHy, z: z1 + tHz)
  let tBL = Vector3(x: x1, y: y1 - tHy, z: z1 - tHz)
  let tBU = Vector3(x: x1, y: y1 + tHy, z: z1 - tHz)

  if not mirrorX:
    pushQuad(verts, norms, cols, rFU, tFU, tBU, rBU, col) # Top
    pushQuad(verts, norms, cols, rBL, tBL, tFL, rFL, col) # Bottom
    pushQuad(verts, norms, cols, rFL, tFL, tFU, rFU, col) # Leading edge (+Z)
    pushQuad(verts, norms, cols, rBU, tBU, tBL, rBL, col) # Trailing edge (-Z)
    pushQuad(verts, norms, cols, tFL, tBL, tBU, tFU, col) # Tip cap (+X)
    pushQuad(verts, norms, cols, rBL, rFL, rFU, rBU, col) # Root cap (-X)
  else:
    pushQuad(verts, norms, cols, tFU, rFU, rBU, tBU, col) # Top
    pushQuad(verts, norms, cols, tBL, rBL, rFL, tFL, col) # Bottom
    pushQuad(verts, norms, cols, tFL, rFL, rFU, tFU, col) # Leading edge (+Z)
    pushQuad(verts, norms, cols, tBU, rBU, rBL, tBL, col) # Trailing edge (-Z)
    pushQuad(verts, norms, cols, tBL, tFL, tFU, tBU, col) # Tip cap (-X)
    pushQuad(verts, norms, cols, rFL, rBL, rBU, rFU, col) # Root cap (+X)

proc computeSegs(worldPos: Vector3, radius, h: float32, baseSegs: int, lodScale: float32, camPos: Vector3, adaptiveScale: float32): int {.noinline.} =
  let base = max(6, int(round(baseSegs.float32 * lodScale)))
  if adaptiveScale <= 0.0'f32:
    return min(192, base)
  let dx = worldPos.x - camPos.x
  let dy = (worldPos.y + h * 0.5'f32) - camPos.y
  let dz = worldPos.z - camPos.z
  let dist = max(0.5'f32, sqrt(dx * dx + dy * dy + dz * dz) - radius)
  let screenSegs = int(round((radius * adaptiveScale) / dist))
  result = clamp(max(base, screenSegs), 8, 192)

when not defined(noRaylib):
  type
    Svg3dModel* = object
      meshes*: seq[Mesh]
      materialIds*: seq[int]

    JointNode* = object
      name*: string
      parent*: int
      pivot*: Vector3
      model*: Svg3dModel

    Svg3dRig* = object
      joints*: seq[JointNode]

type
  MatBuf* = object
    id*: int
    verts*, norms*: seq[Vector3]
    cols*: seq[Color]

when not defined(noRaylib):
  proc uploadBuffers(dst: var Mesh, verts, norms: seq[Vector3], cols: seq[Color]) {.noinline.} =
    let vCount = verts.len.int32
    let vecBytes = uint32(vCount * sizeof(Vector3))
    let colBytes = uint32(vCount * sizeof(Color))
    var raw = RawMesh(
      vertexCount: vCount,
      triangleCount: vCount div 3,
      vertices: cast[ptr UncheckedArray[Vector3]](cCalloc(1, vecBytes.csize_t)),
      normals: cast[ptr UncheckedArray[Vector3]](cCalloc(1, vecBytes.csize_t)),
      colors: cast[ptr UncheckedArray[Color]](cCalloc(1, colBytes.csize_t))
    )
    for i in 0 ..< verts.len:
      raw.vertices[i] = verts[i]
      raw.normals[i] = norms[i]
      raw.colors[i] = cols[i]
    cast[ptr RawMesh](addr dst)[] = raw
    uploadMesh(dst, false)

# --- Binary Decoder -> per-material geometry buffers ---
proc decodeBuffers(data: openArray[uint8], palette: openArray[Color], lodScale: float32, camPos: Vector3, adaptiveScale: float32): seq[MatBuf] =
  # verts/norms/cols always hold the CURRENT material's geometry; the other materials' buffers
  # are parked in mv/mn/mc and swapped in by selectMaterial (O(1), no copying).
  var verts: seq[Vector3]
  var norms: seq[Vector3]
  var cols: seq[Color]
  var mv: seq[seq[Vector3]]
  var mn: seq[seq[Vector3]]
  var mc: seq[seq[Color]]
  var curMat = 0
  var pc = 0

  proc ensureMat(n: int) =
    while mv.len <= n:
      mv.add(newSeq[Vector3]()); mn.add(newSeq[Vector3]()); mc.add(newSeq[Color]())

  proc selectMaterial(id: int) =
    if id == curMat: return
    ensureMat(max(id, curMat))
    swap(verts, mv[curMat]); swap(norms, mn[curMat]); swap(cols, mc[curMat])   # park current
    swap(verts, mv[id]); swap(norms, mn[id]); swap(cols, mc[id])               # load new
    curMat = id

  template readI16(): float32 =
    let raw = cast[int16](uint16(data[pc]) or (uint16(data[pc + 1]) shl 8))
    pc += 2
    raw.float32 * 0.01'f32

  template readU16(): float32 =
    let raw = uint16(data[pc]) or (uint16(data[pc + 1]) shl 8)
    pc += 2
    raw.float32 * 0.01'f32

  template readVec3(): Vector3 =
    Vector3(x: readI16(), y: readI16(), z: readI16())

  # Colour field: a palette id, or 0xFF followed by inline r,g,b,a.
  template readColor(): Color =
    if data[pc] == ColorInline:
      let inl = Color(r: data[pc + 1], g: data[pc + 2], b: data[pc + 3], a: data[pc + 4])
      pc += 5
      inl
    else:
      let pal = palette[data[pc]]
      inc pc
      pal

  proc evalOp(data: openArray[uint8], palette: openArray[Color], offset: Vector3, mirrorX, mirrorZ: bool) =
    let op = Svg3dOp(data[pc]); inc pc
    case op
    of OpEnd: discard
    of OpMaterial:
      let id = data[pc].int; inc pc
      selectMaterial(id)
    of OpBox:
      var p = readVec3(); let sz = readVec3(); let col = readColor()
      if mirrorX: p.x = -p.x
      if mirrorZ: p.z = -p.z
      addBoxGeom(verts, norms, cols, Vector3(x: p.x + offset.x, y: p.y + offset.y, z: p.z + offset.z), sz, col)
    of OpCylinder:
      var p = readVec3(); let r = readU16(); let h = readU16()
      let baseSegs = data[pc].int; inc pc; let col = readColor()
      if mirrorX: p.x = -p.x
      if mirrorZ: p.z = -p.z
      let worldPos = Vector3(x: p.x + offset.x, y: p.y + offset.y, z: p.z + offset.z)
      let segs = computeSegs(worldPos, r, h, baseSegs, lodScale, camPos, adaptiveScale)
      addCylGeom(verts, norms, cols, worldPos, r, r, h, segs, col)
    of OpCone:
      var p = readVec3(); let r = readU16(); let h = readU16()
      let baseSegs = data[pc].int; inc pc; let col = readColor()
      if mirrorX: p.x = -p.x
      if mirrorZ: p.z = -p.z
      let worldPos = Vector3(x: p.x + offset.x, y: p.y + offset.y, z: p.z + offset.z)
      let segs = computeSegs(worldPos, r, h, baseSegs, lodScale, camPos, adaptiveScale)
      addCylGeom(verts, norms, cols, worldPos, 0.0'f32, r, h, segs, col)
    of OpDome:
      var p = readVec3(); let r = readU16(); let h = readU16()
      let baseSegs = data[pc].int; inc pc; let col = readColor()
      if mirrorX: p.x = -p.x
      if mirrorZ: p.z = -p.z
      let worldPos = Vector3(x: p.x + offset.x, y: p.y + offset.y, z: p.z + offset.z)
      let segs = computeSegs(worldPos, r, h, baseSegs, lodScale, camPos, adaptiveScale)
      addDomeGeom(verts, norms, cols, worldPos, r, h, segs, col)
    of OpSphere:
      var p = readVec3(); let r = readU16(); let ry = readU16()
      let baseSegs = data[pc].int; inc pc; let col = readColor()
      if mirrorX: p.x = -p.x
      if mirrorZ: p.z = -p.z
      let worldPos = Vector3(x: p.x + offset.x, y: p.y + offset.y, z: p.z + offset.z)
      let segs = computeSegs(worldPos, r, ry * 2.0'f32, baseSegs, lodScale, camPos, adaptiveScale)
      if r > 0.0001'f32 and ry > 0.0001'f32:
        addSphereGeom(verts, norms, cols, worldPos, r, ry, segs, col)
    of OpArch:
      var p = readVec3(); let w = readU16(); let h = readU16(); let d = readU16(); let thick = readU16()
      let baseSegs = data[pc].int; inc pc; let col = readColor()
      if mirrorX: p.x = -p.x
      if mirrorZ: p.z = -p.z
      let worldPos = Vector3(x: p.x + offset.x, y: p.y + offset.y, z: p.z + offset.z)
      let segs = computeSegs(worldPos, w * 0.5'f32, h, baseSegs, lodScale, camPos, adaptiveScale)
      addArchGeom(verts, norms, cols, worldPos, w, h, d, thick, segs, col)
    of OpWedge:
      var p = readVec3(); let sz = readVec3(); var dir = data[pc]; inc pc; let col = readColor()
      if mirrorX:
        p.x = -p.x
        if dir == 0'u8: dir = 1'u8 elif dir == 1'u8: dir = 0'u8
      if mirrorZ:
        p.z = -p.z
        if dir == 2'u8: dir = 3'u8 elif dir == 3'u8: dir = 2'u8
      addWedgeGeom(verts, norms, cols, Vector3(x: p.x + offset.x, y: p.y + offset.y, z: p.z + offset.z), sz, dir, col)
    of OpFrustum:
      var p = readVec3(); let rBot = readU16(); let rTop = readU16(); let h = readU16()
      let baseSegs = data[pc].int; inc pc; let col = readColor()
      if mirrorX: p.x = -p.x
      if mirrorZ: p.z = -p.z
      let worldPos = Vector3(x: p.x + offset.x, y: p.y + offset.y, z: p.z + offset.z)
      let segs = computeSegs(worldPos, max(rBot, rTop), h, baseSegs, lodScale, camPos, adaptiveScale)
      addCylGeom(verts, norms, cols, worldPos, rTop, rBot, h, segs, col)
    of OpStairs:
      var p = readVec3(); let sz = readVec3(); let steps = data[pc].int; inc pc
      var dir = data[pc]; inc pc; let col = readColor()
      if mirrorX:
        p.x = -p.x
        if dir == 0'u8: dir = 1'u8 elif dir == 1'u8: dir = 0'u8
      if mirrorZ:
        p.z = -p.z
        if dir == 2'u8: dir = 3'u8 elif dir == 3'u8: dir = 2'u8
      addStairsGeom(verts, norms, cols, Vector3(x: p.x + offset.x, y: p.y + offset.y, z: p.z + offset.z), sz, steps, dir, col)
    of OpWing:
      var p = readVec3()
      let span = readU16(); let cRoot = readU16(); let cTip = readU16()
      let tRoot = readU16(); let tTip = readU16()
      let sweep = readI16(); let dihedral = readI16()
      let col = readColor()
      if mirrorX: p.x = -p.x
      if mirrorZ: p.z = -p.z
      let sZ = if mirrorZ: -sweep else: sweep
      addWingGeom(verts, norms, cols, Vector3(x: p.x + offset.x, y: p.y + offset.y, z: p.z + offset.z),
                  span, cRoot, cTip, tRoot, tTip, sZ, dihedral, mirrorX, col)
    of OpRotY:
      var deg = readI16()
      if mirrorX xor mirrorZ: deg = -deg
      let vStart = verts.len
      evalOp(data, palette, Vector3(), mirrorX, mirrorZ)
      rotateVertsY(verts, norms, vStart, Vector3(), deg * (PI / 180.0'f32))
      for i in vStart ..< verts.len:
        verts[i].x += offset.x; verts[i].y += offset.y; verts[i].z += offset.z
    of OpRotX:
      let deg = readI16()
      let startV = verts.len
      evalOp(data, palette, offset, mirrorX, mirrorZ)
      let rad = degToRad(deg)
      let c = cos(rad); let sn = sin(rad)
      if startV < verts.len:
        var cy, cz = 0.0'f32
        for i in startV ..< verts.len: cy += verts[i].y; cz += verts[i].z
        let inv = 1.0'f32 / float32(verts.len - startV); cy *= inv; cz *= inv
        for i in startV ..< verts.len:
          let vy = verts[i].y - cy; let vz = verts[i].z - cz
          verts[i].y = cy + vy * c - vz * sn
          verts[i].z = cz + vy * sn + vz * c
          let ny = norms[i].y; let nz = norms[i].z
          norms[i].y = ny * c - nz * sn
          norms[i].z = ny * sn + nz * c
    of OpRotZ:
      let deg = readI16()
      let startV = verts.len
      evalOp(data, palette, offset, mirrorX, mirrorZ)
      let rad = degToRad(deg)
      let c = cos(rad); let sn = sin(rad)
      if startV < verts.len:
        var cx, cy = 0.0'f32
        for i in startV ..< verts.len: cx += verts[i].x; cy += verts[i].y
        let inv = 1.0'f32 / float32(verts.len - startV); cx *= inv; cy *= inv
        for i in startV ..< verts.len:
          let vx = verts[i].x - cx; let vy = verts[i].y - cy
          verts[i].x = cx + vx * c - vy * sn
          verts[i].y = cy + vx * sn + vy * c
          let nx = norms[i].x; let ny = norms[i].y
          norms[i].x = nx * c - ny * sn
          norms[i].y = nx * sn + ny * c
    of OpMirrorX:
      let saved = pc
      evalOp(data, palette, offset, mirrorX, mirrorZ)
      pc = saved
      evalOp(data, palette, offset, not mirrorX, mirrorZ)
    of OpMirrorZ:
      let saved = pc
      evalOp(data, palette, offset, mirrorX, mirrorZ)
      pc = saved
      evalOp(data, palette, offset, mirrorX, not mirrorZ)
    of OpRingArray, OpRadialArray:
      let isRadial = (op == OpRadialArray)
      var center = readVec3(); let rad = readU16(); let count = data[pc]; inc pc
      if mirrorX: center.x = -center.x
      if mirrorZ: center.z = -center.z
      let childStart = pc
      for k in 0 ..< count.int:
        pc = childStart
        let a = (k.float32 / count.float32) * TAU
        let ringOff = Vector3(x: offset.x + center.x + cos(a) * rad, y: offset.y + center.y, z: offset.z + center.z + sin(a) * rad)
        if isRadial:
          let vStart = verts.len
          evalOp(data, palette, Vector3(), mirrorX, mirrorZ)
          rotateVertsY(verts, norms, vStart, Vector3(), -a)
          for i in vStart ..< verts.len:
            verts[i].x += ringOff.x; verts[i].y += ringOff.y; verts[i].z += ringOff.z
        else:
          evalOp(data, palette, ringOff, mirrorX, mirrorZ)
    of OpScatterBricks:
      var center = readVec3(); let rad = readU16(); let h = readU16()
      let count = data[pc]; inc pc; let seed = data[pc]; inc pc; let col = readColor()
      if mirrorX: center.x = -center.x
      if mirrorZ: center.z = -center.z
      var r = initRand(seed.int64)
      for _ in 0 ..< count.int:
        let ang = r.rand(TAU)
        let by = r.rand(1.2'f32 .. (h - 1.2'f32))
        let bPos = Vector3(x: offset.x + center.x + cos(ang) * rad, y: offset.y + center.y + by, z: offset.z + center.z + sin(ang) * rad)
        addBoxGeom(verts, norms, cols, bPos, Vector3(x: 0.65'f32, y: 0.35'f32, z: 0.65'f32), col)
    of OpJoint:
      let nLen = data[pc].int; pc += 1 + nLen + 6
      let pLen = data[pc].int; pc += 1 + pLen

  while pc < data.len:
    if Svg3dOp(data[pc]) == OpEnd: break
    evalOp(data, palette, Vector3(), false, false)

  ensureMat(curMat)
  swap(verts, mv[curMat]); swap(norms, mn[curMat]); swap(cols, mc[curMat])
  for id in 0 ..< mv.len:
    if mv[id].len > 0:
      result.add(MatBuf(id: id, verts: move(mv[id]), norms: move(mn[id]), cols: move(mc[id])))

when not defined(noRaylib):
  proc decodeSvg3dModel*(data: openArray[uint8], palette: openArray[Color], lodScale = 1.0'f32, camPos = Vector3(), adaptiveScale = 0.0'f32): Svg3dModel =
    ## One mesh per material id (files without `material` ops give a single mesh with id 0).
    for b in decodeBuffers(data, palette, lodScale, camPos, adaptiveScale):
      result.meshes.setLen(result.meshes.len + 1)
      uploadBuffers(result.meshes[^1], b.verts, b.norms, b.cols)
      result.materialIds.add(b.id)


proc decodeSvg3dBuffers*(data: openArray[uint8], palette: openArray[Color],
                         lodScale = 1.0'f32, camPos = Vector3(), adaptiveScale = 0.0'f32): seq[MatBuf] =
  decodeBuffers(data, palette, lodScale, camPos, adaptiveScale)

when not defined(noRaylib):
  proc decodeSvg3d*(data: openArray[uint8], palette: openArray[Color], lodScale = 1.0'f32, camPos = Vector3(), adaptiveScale = 0.0'f32): Mesh =
    ## Legacy single-mesh entry point: all materials are merged into one mesh (material tags
    ## are ignored), so existing callers keep working unchanged.
    var v: seq[Vector3]
    var n: seq[Vector3]
    var c: seq[Color]
    for b in decodeBuffers(data, palette, lodScale, camPos, adaptiveScale):
      v.add(b.verts); n.add(b.norms); c.add(b.cols)
    uploadBuffers(result, v, n, c)

  proc decodeSvg3dRig*(data: openArray[uint8], palette: openArray[Color], lodScale = 1.0'f32, camPos = Vector3(), adaptiveScale = 0.0'f32): Svg3dRig =
    ## Decodes v4 `joint <name> <px> <py> <pz> [parent]` blocks into a rigid bone hierarchy.
    ## Files without `joint` ops produce a single "root" joint at (0,0,0), identical to Svg3dModel.
    var slices: seq[tuple[name, parentName: string, pivot: Vector3, bytes: seq[uint8]]]
    slices.add(("root", "", Vector3(), @[]))
    var curSlice = 0
    var pc = 0

    template skipBytes(n: int) = pc += n
    template skipColor() =
      if data[pc] == ColorInline: pc += 5 else: inc pc

    proc copyOpBytes(data: openArray[uint8], dst: var seq[uint8]) =
      let startPc = pc
      let op = Svg3dOp(data[pc]); inc pc
      case op
      of OpEnd: discard
      of OpMaterial: skipBytes(1)
      of OpBox: skipBytes(12); skipColor()
      of OpCylinder, OpCone, OpDome, OpSphere: skipBytes(11); skipColor()
      of OpArch: skipBytes(15); skipColor()
      of OpWedge: skipBytes(13); skipColor()
      of OpFrustum: skipBytes(13); skipColor()
      of OpStairs: skipBytes(14); skipColor()
      of OpWing: skipBytes(20); skipColor()
      of OpScatterBricks: skipBytes(12); skipColor()
      of OpRotY, OpRotX, OpRotZ:
        skipBytes(2)
        for b in startPc ..< pc: dst.add(data[b])
        copyOpBytes(data, dst); return
      of OpMirrorX, OpMirrorZ:
        for b in startPc ..< pc: dst.add(data[b])
        copyOpBytes(data, dst); return
      of OpRingArray, OpRadialArray:
        skipBytes(9)
        for b in startPc ..< pc: dst.add(data[b])
        copyOpBytes(data, dst); return
      of OpJoint: discard
      for b in startPc ..< pc: dst.add(data[b])

    while pc < data.len:
      let op = Svg3dOp(data[pc])
      if op == OpEnd: break
      if op == OpJoint:
        inc pc
        let nLen = data[pc].int; inc pc
        var jName = newString(nLen)
        for i in 0 ..< nLen: jName[i] = data[pc].char; inc pc
        let rx = cast[int16](uint16(data[pc]) or (uint16(data[pc + 1]) shl 8)).float32 * 0.01'f32; pc += 2
        let ry = cast[int16](uint16(data[pc]) or (uint16(data[pc + 1]) shl 8)).float32 * 0.01'f32; pc += 2
        let rz = cast[int16](uint16(data[pc]) or (uint16(data[pc + 1]) shl 8)).float32 * 0.01'f32; pc += 2
        let pLen = data[pc].int; inc pc
        var pName = newString(pLen)
        for i in 0 ..< pLen: pName[i] = data[pc].char; inc pc
        slices.add((jName, pName, Vector3(x: rx, y: ry, z: rz), @[]))
        curSlice = slices.high
      else:
        copyOpBytes(data, slices[curSlice].bytes)

    result.joints = newSeq[JointNode](slices.len)
    for idx, s in slices:
      var parentIdx = if idx == 0: -1 else: 0
      if s.parentName.len > 0:
        for j in 0 ..< idx:
          if slices[j].name == s.parentName:
            parentIdx = j; break
      result.joints[idx].name = s.name
      result.joints[idx].parent = parentIdx
      result.joints[idx].pivot = s.pivot
      if idx > 0 and s.bytes.len == 0: continue
      var b = s.bytes
      b.add(OpEnd.uint8)
      let localCam = Vector3(x: camPos.x - s.pivot.x, y: camPos.y - s.pivot.y, z: camPos.z - s.pivot.z)
      var bufs = decodeBuffers(b, palette, lodScale, localCam, adaptiveScale)
      for bi in 0 ..< bufs.len:
        for i in 0 ..< bufs[bi].verts.len:
          bufs[bi].verts[i].x -= s.pivot.x
          bufs[bi].verts[i].y -= s.pivot.y
          bufs[bi].verts[i].z -= s.pivot.z
        result.joints[idx].model.meshes.setLen(result.joints[idx].model.meshes.len + 1)
        uploadBuffers(result.joints[idx].model.meshes[^1], bufs[bi].verts, bufs[bi].norms, bufs[bi].cols)
        result.joints[idx].model.materialIds.add(bufs[bi].id)


proc parseTokensToBinary(tokens: seq[string], idx: var int, buf: var seq[uint8], nested = false) =
  let cmd = tokens[idx].toLowerAscii(); inc idx
  template f32(): float32 =
    let v = parseFloat(tokens[idx]).float32; inc idx; v
  template u8(): uint8 =
    let v = parseInt(tokens[idx]).uint8; inc idx; v
  template v3(): Vector3 =
    Vector3(x: f32(), y: f32(), z: f32())
  template colr(): ColorRef =
    let v = parseColorToken(tokens[idx]); inc idx; v

  case cmd
  of "box":
    buf.emitBox(v3(), v3(), colr())
  of "cylinder":
    buf.emitCylinder(v3(), f32(), f32(), u8(), colr())
  of "cone":
    buf.emitCone(v3(), f32(), f32(), u8(), colr())
  of "dome":
    buf.emitDome(v3(), f32(), f32(), u8(), colr())
  of "sphere":
    buf.emitSphere(v3(), f32(), f32(), u8(), colr())   # sphere cx cy cz radius radiusY segs color
  of "arch":
    buf.emitArch(v3(), f32(), f32(), f32(), f32(), u8(), colr())
  of "wedge":
    buf.emitWedge(v3(), v3(), u8(), colr())
  of "frustum":
    buf.emitFrustum(v3(), f32(), f32(), f32(), u8(), colr())
  of "stairs":
    buf.emitStairs(v3(), v3(), u8(), u8(), colr())
  of "wing":
    buf.emitWing(v3(), f32(), f32(), f32(), f32(), f32(), f32(), f32(), colr())
  of "rot_y":
    buf.emitRotY(f32())
    parseTokensToBinary(tokens, idx, buf, true)
  of "rot_x":
    buf.emitRotX(f32())
    parseTokensToBinary(tokens, idx, buf, true)
  of "rot_z":
    buf.emitRotZ(f32())
    parseTokensToBinary(tokens, idx, buf, true)
  of "material":
    if nested:
      raise newException(ValueError, "'material' is a top-level state op; it cannot be the child of mirror/rot_y/array ops")
    let id = parseInt(tokens[idx]); inc idx
    if id < 0 or id > 255:
      raise newException(ValueError, "Material id out of range (0..255): " & $id)
    buf.emitMaterial(id.uint8)
  of "mirror_x":
    buf.emitMirrorX()
    parseTokensToBinary(tokens, idx, buf, true)
  of "mirror_z":
    buf.emitMirrorZ()
    parseTokensToBinary(tokens, idx, buf, true)
  of "ring_array":
    buf.emitRingArray(v3(), f32(), u8())
    parseTokensToBinary(tokens, idx, buf, true)
  of "radial_array":
    buf.emitRadialArray(v3(), f32(), u8())
    parseTokensToBinary(tokens, idx, buf, true)
  of "scatter_bricks":
    buf.emitScatterBricks(v3(), f32(), f32(), u8(), u8(), colr())
  of "joint":
    if nested:
      raise newException(ValueError, "'joint' is a top-level state op; it cannot be nested")
    let jName = tokens[idx]; inc idx
    let piv = v3()
    var pName = ""
    # Optional parent name: present if next token is not a known command
    const KnownCmds = ["box", "cylinder", "cone", "dome", "sphere", "arch", "wedge", "frustum",
                       "stairs", "wing", "rot_y", "rot_x", "rot_z", "material", "mirror_x", "mirror_z",
                       "ring_array", "radial_array", "scatter_bricks", "joint"]
    if idx < tokens.len and tokens[idx].toLowerAscii() notin KnownCmds:
      pName = tokens[idx]; inc idx
    buf.emitJoint(jName, piv, pName)
  else:
    raise newException(ValueError, "Unknown .3dsvg opcode: " & cmd)

proc textToBinarySvg3d*(text: string): seq[uint8] =
  var tokens: seq[string]
  for rawLine in text.splitLines():
    let line = rawLine.split("#")[0].strip()
    if line.len > 0:
      for tok in line.splitWhitespace():
        tokens.add(tok)
  var idx = 0
  while idx < tokens.len:
    parseTokensToBinary(tokens, idx, result)
  result.add(OpEnd.uint8)

proc saveSvg3d*(path: string, data: openArray[uint8])
proc compileSvg3d*(txtPath, binPath: string) =
  let bin = textToBinarySvg3d(readFile(txtPath))
  saveSvg3d(binPath, bin)

# --- .3dsvg Disk File Format ---
proc saveSvg3d*(path: string, data: openArray[uint8]) =
  var f = open(path, fmWrite)
  defer: f.close()
  var header = [0x33'u8, 0x44'u8, 0x53'u8, 0x56'u8, 0x01'u8] # "3DSV" v1
  discard f.writeBytes(header, 0, header.len)
  if data.len > 0:
    discard f.writeBytes(data, 0, data.len)

proc readSvg3dBytes(path: string): seq[uint8] =
  let raw = readFile(path)
  if raw.len >= 5 and raw[0] == '3' and raw[1] == 'D' and raw[2] == 'S' and raw[3] == 'V':
    result = newSeq[uint8](raw.len - 5)
    for i in 5 ..< raw.len: result[i - 5] = raw[i].uint8
  else:
    result = textToBinarySvg3d(raw)

when not defined(noRaylib):
  proc loadSvg3dModel*(path: string, palette: openArray[Color], lodScale = 1.0'f32, camPos = Vector3(), adaptiveScale = 0.0'f32): Svg3dModel =
    decodeSvg3dModel(readSvg3dBytes(path), palette, lodScale, camPos, adaptiveScale)

  proc loadSvg3d*(path: string, palette: openArray[Color], lodScale = 1.0'f32, camPos = Vector3(), adaptiveScale = 0.0'f32): Mesh =
    decodeSvg3d(readSvg3dBytes(path), palette, lodScale, camPos, adaptiveScale)

  proc loadSvg3dRig*(path: string, palette: openArray[Color], lodScale = 1.0'f32, camPos = Vector3(), adaptiveScale = 0.0'f32): Svg3dRig =
    decodeSvg3dRig(readSvg3dBytes(path), palette, lodScale, camPos, adaptiveScale)
