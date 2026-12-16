proc cCalloc(nmemb, size: csize_t): pointer {.importc: "calloc", header: "<stdlib.h>".}
import raylib, rlgl, svg3d, std/[math, random, strformat]

const
  NumBeacons = 12
  NumRings = 36

  VertShader = """
#version 330
layout(location = 0) in vec3 vertexPosition;
layout(location = 2) in vec3 vertexNormal;
layout(location = 3) in vec4 vertexColor;
uniform mat4 mvp;
uniform vec3 modelOffset;
out vec3 fragWorldPos;
out vec3 fragNormal;
out vec4 fragColor;
void main() {
    fragWorldPos = vertexPosition + modelOffset;
    fragNormal = normalize(vertexNormal);
    fragColor = vertexColor;
    gl_Position = mvp * vec4(vertexPosition, 1.0);
}
"""

  TerrainFragShader = """
#version 330
in vec3 fragWorldPos;
in vec3 fragNormal;
uniform vec3 camPos;
uniform vec3 sunDir;
uniform vec4 beacons[12];
uniform float litRatio;
out vec4 finalColor;

void main() {
    vec3 n = normalize(fragNormal);
    float slope = 1.0 - max(n.y, 0.0);

    vec3 grass = vec3(0.24, 0.52, 0.27);
    vec3 rock  = vec3(0.42, 0.40, 0.38);
    vec3 snow  = vec3(0.92, 0.95, 0.98);

    vec3 baseCol = mix(grass, rock, smoothstep(0.16, 0.35, slope));
    float snowMask = smoothstep(24.0, 38.0, fragWorldPos.y) * (1.0 - smoothstep(0.25, 0.45, slope));
    baseCol = mix(baseCol, snow, snowMask);

    float diff = max(dot(n, normalize(sunDir)), 0.0);
    vec3 skyTint = mix(vec3(0.26, 0.33, 0.46), vec3(0.36, 0.34, 0.42), litRatio);
    vec3 sunTint = mix(vec3(0.95, 0.90, 0.80), vec3(1.05, 0.85, 0.62), litRatio);
    vec3 litColor = baseCol * (skyTint + diff * sunTint);

    float clearFactor = 1.0;
    for (int i = 0; i < 12; i++) {
        if (beacons[i].w > 0.5) {
            float d = length(fragWorldPos.xz - beacons[i].xz);
            clearFactor *= smoothstep(45.0, 240.0, d);
        }
    }

    float dist = length(fragWorldPos - camPos);
    float distFactor = 1.0 - exp(-dist * mix(0.0042, 0.0011, litRatio) * (0.20 + 0.80 * clearFactor));
    float heightFactor = exp(-max(fragWorldPos.y + 18.0, 0.0) * 0.032);
    float fogAmount = clamp(distFactor * (0.35 + 0.65 * heightFactor), 0.0, 0.96);

    vec3 fogColor = mix(vec3(0.72, 0.82, 0.92), vec3(0.95, 0.82, 0.68), litRatio);
    finalColor = vec4(mix(litColor, fogColor, fogAmount), 1.0);
}
"""

  StoneFragShader = """
#version 330
in vec3 fragWorldPos;
in vec3 fragNormal;
in vec4 fragColor;
uniform vec3 camPos;
uniform vec3 sunDir;
uniform float litRatio;
out vec4 finalColor;

float hash21(vec2 p) {
    p = fract(p * vec2(123.34, 456.21));
    p += dot(p, p + 45.32);
    return fract(p.x * p.y);
}

void main() {
    vec3 n = normalize(fragNormal);
    vec2 uv = (abs(n.x) > abs(n.z)) ? fragWorldPos.zy : fragWorldPos.xy;
    uv *= vec2(1.4, 2.8);

    float row = floor(uv.y);
    uv.x += mod(row, 2.0) * 0.5;
    vec2 cell = floor(uv);
    vec2 f = fract(uv);

    float border = step(0.07, f.x) * step(0.11, f.y);
    float shade = 0.82 + 0.28 * hash21(cell);
    vec3 stoneCol = fragColor.rgb * shade * mix(0.55, 1.0, border);

    float diff = max(dot(n, normalize(sunDir)), 0.0);
    vec3 litColor = stoneCol * (vec3(0.30, 0.34, 0.42) + diff * vec3(1.0, 0.92, 0.80));

    float dist = length(fragWorldPos - camPos);
    float fogAmount = clamp(1.0 - exp(-dist * mix(0.006, 0.0028, litRatio)), 0.0, 1.0);
    vec3 fogColor = mix(vec3(0.72, 0.82, 0.92), vec3(0.95, 0.82, 0.68), litRatio);
    finalColor = vec4(mix(litColor, fogColor, fogAmount), 1.0);
}
"""

  GliderFragShader = """
#version 330
in vec3 fragWorldPos;
in vec3 fragNormal;
in vec4 fragColor;
uniform vec3 sunDir;
uniform vec3 camPos;
uniform int isGlass;
out vec4 finalColor;

void main() {
    vec3 n = normalize(fragNormal);
    vec3 l = normalize(sunDir);
    float diff = max(dot(n, l), 0.0);
    vec3 litColor = fragColor.rgb * (vec3(0.36, 0.40, 0.46) + diff * vec3(1.0, 0.96, 0.90));

    float outAlpha = fragColor.a;
    if (isGlass == 1) {
        vec3 v = normalize(camPos - fragWorldPos);
        vec3 r = reflect(-v, n);
        vec3 h = normalize(l + v);
        float spec = pow(max(dot(n, h), 0.0), 64.0) * 1.6;
        float fresnel = pow(1.0 - max(dot(n, v), 0.0), 2.2);

        // Sky + horizon + diagonal glass glare streak
        float horizon = smoothstep(-0.15, 0.35, r.y);
        vec3 envRefl = mix(vec3(0.08, 0.14, 0.22), vec3(0.55, 0.82, 1.0), horizon);
        float streak = smoothstep(0.65, 0.92, sin((fragWorldPos.z * 7.0 + fragWorldPos.x * 5.0) + r.x * 3.0));
        envRefl += vec3(0.45, 0.60, 0.75) * streak * 0.55;

        litColor = mix(vec3(0.06, 0.11, 0.18), envRefl, 0.35 + fresnel * 0.65) + vec3(spec);
        outAlpha = mix(0.62, 0.95, fresnel);
    }
    finalColor = vec4(litColor, outAlpha);
}
"""

type
  Beacon = object
    pos: Vector3
    lit: bool
    bricks: seq[Vector3]

  WindRing = object
    pos: Vector3
    rotY: float32
    cooldown: float32

proc terrainHeight(x, z: float32): float32 =
  # 1. Macro continent warping (breaks up grid symmetry at 1,800m scale)
  let wx = x + sin(z * 0.008'f32) * 65.0'f32 + cos(x * 0.013'f32) * 35.0'f32
  let wz = z + cos(x * 0.008'f32) * 65.0'f32 + sin(z * 0.013'f32) * 35.0'f32

  # 2. Huge macro mountain ranges & broad valleys (rotated off-axis)
  let macro1 = sin(wx * 0.0055'f32 + wz * 0.0032'f32) * 34.0'f32
  let macro2 = cos(wx * 0.0038'f32 - wz * 0.0061'f32) * 26.0'f32

  # 3. Sharp alpine ridge chains (smooth C1 ridged multifractal)
  let r1 = sin(wx * 0.016'f32 + wz * 0.011'f32)
  let r2 = cos(wx * 0.012'f32 - wz * 0.019'f32)
  let ridge1 = (1.0'f32 - sqrt(r1 * r1 + 0.04'f32)) * 22.0'f32
  let ridge2 = (1.0'f32 - sqrt(r2 * r2 + 0.05'f32)) * 14.0'f32

  # 4. Medium foothills & fine surface undulation
  let hills = sin(wx * 0.041'f32 - wz * 0.029'f32) * 6.5'f32
  # Distance-attenuated detail frequency (prevents Nyquist stairstepping on distant peaks!)
  let distFromCenter = sqrt(x * x + z * z)
  let detailFade = clamp(1.0'f32 - (distFromCenter - 180.0'f32) / 100.0'f32, 0.0'f32, 1.0'f32)
  let detail = sin(x * 0.16'f32 + z * 0.11'f32) * 0.85'f32 * detailFade

  macro1 + macro2 + ridge1 + ridge2 + hills + detail - 18.0'f32

proc buildTerrainMesh(worldSize: float32, subdivisions: int32, innerHole: float32 = 0.0'f32): Mesh =
  let quads = subdivisions * subdivisions
  let vCount = quads * 6
  let byteSize = uint32(vCount * sizeof(Vector3))

  type RawMesh = object
    vertexCount: int32
    triangleCount: int32
    vertices: ptr UncheckedArray[Vector3]
    texcoords: pointer
    texcoords2: pointer
    normals: ptr UncheckedArray[Vector3]
    tangents: pointer
    colors: pointer
    indices: pointer
    animVertices: pointer
    animNormals: pointer
    boneIds: pointer
    boneWeights: pointer
    boneMatrices: pointer
    boneCount: int32
    vaoId: uint32
    vboId: ptr uint32

  var raw = RawMesh(
    vertexCount: vCount,
    triangleCount: quads * 2,
    vertices: cast[ptr UncheckedArray[Vector3]](cCalloc(1, byteSize.csize_t)),
    normals: cast[ptr UncheckedArray[Vector3]](cCalloc(1, byteSize.csize_t))
  )

  var idx = 0
  template pushVert(px, pz: float32) =
    let py = terrainHeight(px, pz)
    raw.vertices[idx] = Vector3(x: px, y: py, z: pz)
    let eps = 0.25'f32
    let nx = terrainHeight(px - eps, pz) - terrainHeight(px + eps, pz)
    let nz = terrainHeight(px, pz - eps) - terrainHeight(px, pz + eps)
    let len = sqrt(nx * nx + 4.0'f32 * eps * eps + nz * nz)
    raw.normals[idx] = Vector3(x: nx / len, y: (2.0'f32 * eps) / len, z: nz / len)
    inc idx

  let step = worldSize / subdivisions.float32
  let half = worldSize * 0.5'f32
  for gz in 0 ..< subdivisions:
    for gx in 0 ..< subdivisions:
      let x0 = gx.float32 * step - half
      let z0 = gz.float32 * step - half
      let x1 = x0 + step
      let z1 = z0 + step
      if innerHole > 0.0'f32 and abs(x0 + step * 0.5'f32) < innerHole and abs(z0 + step * 0.5'f32) < innerHole:
        continue
      # Counter-clockwise winding facing +Y
      pushVert(x0, z0); pushVert(x0, z1); pushVert(x1, z1)
      pushVert(x0, z0); pushVert(x1, z1); pushVert(x1, z0)

  raw.vertexCount = idx.int32
  raw.triangleCount = (idx div 3).int32
  cast[ptr RawMesh](addr result)[] = raw
  uploadMesh(result, false)


# --- 100% Procedural Math Synthesizer (0 bytes of audio assets!) ---
type
  SynthState = object
    windFilter: float32
    noiseSeed: uint32
    chimeTimer: float32
    chimeFreq: float32
    beaconTimer: float32
    beaconRoot: float32

var synth = SynthState(noiseSeed: 0x12345678'u32)

proc nextNoise(): float32 =
  synth.noiseSeed = synth.noiseSeed * 1664525'u32 + 1013904223'u32
  (float32(synth.noiseSeed shr 8) / 16777216.0'f32) * 2.0'f32 - 1.0'f32

proc fillAudioBuffer(buf: var openArray[int16], speed: float32, boosting: bool, phase: var float32) =
  let dt = 1.0'f32 / 44100.0'f32
  let speedNorm = clamp((speed - 18.0'f32) / 65.0'f32, 0.05'f32, 1.0'f32)
  let cutoff = 0.015'f32 + speedNorm * 0.085'f32 + (if boosting: 0.04'f32 else: 0.0'f32)
  let windGain = 0.08'f32 + speedNorm * 0.24'f32 + (if boosting: 0.10'f32 else: 0.0'f32)

  for i in 0 ..< buf.len:
    phase += dt
    let rawN = nextNoise()
    synth.windFilter += cutoff * (rawN - synth.windFilter)
    var sample = synth.windFilter * windGain

    if synth.chimeTimer > 0.0'f32:
      synth.chimeTimer -= dt
      let env = clamp(synth.chimeTimer / 0.55'f32, 0.0'f32, 1.0'f32)
      let f = synth.chimeFreq * (if synth.chimeTimer < 0.35'f32: 1.5'f32 else: 1.0'f32)
      sample += sin(phase * TAU * f) * env * env * 0.28'f32

    if synth.beaconTimer > 0.0'f32:
      synth.beaconTimer -= dt
      let env = clamp(synth.beaconTimer / 1.4'f32, 0.0'f32, 1.0'f32)
      let r = synth.beaconRoot
      let chord = sin(phase * TAU * r) + 0.7'f32 * sin(phase * TAU * r * 1.25'f32) + 0.5'f32 * sin(phase * TAU * r * 1.5'f32)
      sample += chord * env * env * 0.18'f32

    buf[i] = int16(clamp(sample, -0.95'f32, 0.95'f32) * 32767.0'f32)

proc buildGliderMaterials(gliderShader: Shader, matIds: openArray[int]): seq[Material] =
  for _ in matIds:
    var m = loadMaterialDefault()
    m.shader = gliderShader
    result.add(m)

proc drawGlider(model: Svg3dModel, mats: seq[Material], gliderShader: Shader, sunLoc, camLoc, offsetLoc, glassLoc: ShaderLocation, sunDir, camPos, gliderPos: Vector3) =
  setShaderValue(gliderShader, sunLoc, sunDir)
  setShaderValue(gliderShader, camLoc, camPos)
  setShaderValue(gliderShader, offsetLoc, gliderPos)
  for pass in 0 .. 1:
    if pass == 1: beginBlendMode(Alpha)
    for i in 0 ..< model.meshes.len:
      let matId = model.materialIds[i]
      if (pass == 0 and matId == 1) or (pass == 1 and matId != 1): continue
      let isGlassVal: int32 = if matId == 1: 1 else: 0
      setShaderValue(gliderShader, glassLoc, isGlassVal)
      drawMesh(model.meshes[i], mats[i], Matrix(m0: 1, m5: 1, m10: 1, m15: 1))
    if pass == 1: endBlendMode()

proc main() =
  setConfigFlags(flags(Msaa4xHint))
  initWindow(1280, 720, "Beacon of the Valley")
  if not isWindowReady():
    clearWindowState(flags(Msaa4xHint))
    initWindow(1280, 720, "Beacon of the Valley")
  defer: closeWindow()
  initAudioDevice()
  defer: closeAudioDevice()
  setAudioStreamBufferSizeDefault(2048)
  var stream = loadAudioStream(44100, 16, 1)
  playAudioStream(stream)
  var audioBuf: array[2048, int16]
  var audioPhase = 0.0'f32
  setTargetFPS(60)

  var rng = initRand(1337)

  var terrainShader = loadShaderFromMemory(VertShader, TerrainFragShader)
  var stoneShader = loadShaderFromMemory(VertShader, StoneFragShader)
  var gliderShader = loadShaderFromMemory(VertShader, GliderFragShader)

  let tCamLoc = getShaderLocation(terrainShader, "camPos")
  let tSunLoc = getShaderLocation(terrainShader, "sunDir")
  let tBeaconsLoc = getShaderLocation(terrainShader, "beacons")
  let tLitLoc = getShaderLocation(terrainShader, "litRatio")
  let tOffsetLoc = getShaderLocation(terrainShader, "modelOffset")

  let sCamLoc = getShaderLocation(stoneShader, "camPos")
  let sSunLoc = getShaderLocation(stoneShader, "sunDir")
  let sLitLoc = getShaderLocation(stoneShader, "litRatio")
  let sOffsetLoc = getShaderLocation(stoneShader, "modelOffset")

  let gSunLoc = getShaderLocation(gliderShader, "sunDir")
  let gCamLoc = getShaderLocation(gliderShader, "camPos")
  let gOffsetLoc = getShaderLocation(gliderShader, "modelOffset")
  let gGlassLoc = getShaderLocation(gliderShader, "isGlass")

  let sunDir = Vector3(x: 0.6'f32, y: 0.8'f32, z: 0.4'f32)
  setShaderValue(terrainShader, tSunLoc, sunDir)
  setShaderValue(stoneShader, sSunLoc, sunDir)

  var terrainMesh = buildTerrainMesh(480.0'f32, 260)
  var terrain = loadModelFromMesh(terrainMesh)
  terrain.Model.materials[0].shader = terrainShader

  var outerTerrainMesh = buildTerrainMesh(1800.0'f32, 220, innerHole = 232.0'f32)
  var outerTerrain = loadModelFromMesh(outerTerrainMesh)
  outerTerrain.Model.materials[0].shader = terrainShader

  const Palette = [
    Color(r: 148, g: 145, b: 140, a: 255), # 0: Light limestone
    Color(r: 112, g: 110, b: 108, a: 255), # 1: Dark slate trim
    Color(r: 245, g: 245, b: 248, a: 255), # 2: Canvas wing white
    Color(r: 165, g: 108, b: 62,  a: 255), # 3: Cedar wood fuselage
    Color(r: 215, g: 48,  b: 48,  a: 255), # 4: Crimson accent
    Color(r: 36,  g: 98,  b: 48,  a: 255)  # 5: Pine foliage green
  ]

  var towerMesh = loadSvg3d("tower.3dsvg", Palette, lodScale = 1.25'f32)
  var towerModel = loadModelFromMesh(towerMesh)
  towerModel.Model.materials[0].shader = stoneShader

  var glider = loadSvg3dModel("glider.3dsvg", Palette, lodScale = 1.0'f32)
  var gliderMats = buildGliderMaterials(gliderShader, glider.materialIds)

  var castleMesh = loadSvg3d("castle.3dsvg", Palette, lodScale = 1.25'f32)
  var castleModel = loadModelFromMesh(castleMesh)
  castleModel.Model.materials[0].shader = stoneShader
  
  var colosseumMesh = loadSvg3d("sky_colosseum.3dsvg", Palette, lodScale = 0.75'f32)
  var colosseumModel = loadModelFromMesh(colosseumMesh)
  wasMoved(colosseumMesh)
  colosseumModel.Model.materials[0].shader = stoneShader

  var treeMesh = loadSvg3d("tree.3dsvg", Palette, lodScale = 1.0'f32)
  var treeModel = loadModelFromMesh(treeMesh)

  # Deterministically scatter 600 trees in low grassy valleys (slope-checked!)
  var treeTransforms: seq[tuple[pos: Vector3, scale: float32]]
  for _ in 0 ..< 2600:
    if treeTransforms.len >= 1100: break
    let tx = rng.rand(-750.0'f32 .. 750.0'f32)
    let tz = rng.rand(-750.0'f32 .. 750.0'f32)
    let ty = terrainHeight(tx, tz)
    let slope = abs(terrainHeight(tx + 1.0'f32, tz) - ty) + abs(terrainHeight(tx, tz + 1.0'f32) - ty)
    if ty < 12.0'f32 and slope < 0.45'f32:
      treeTransforms.add((Vector3(x: tx, y: ty - 0.2'f32, z: tz), rng.rand(0.95'f32 .. 1.85'f32)))

  var beacons: array[NumBeacons, Beacon]
  let beaconCoords = [
    (0.0'f32, 110.0'f32), (-150.0'f32, 95.0'f32), (165.0'f32, 85.0'f32),
    (-260.0'f32, -110.0'f32), (245.0'f32, -130.0'f32), (-60.0'f32, -260.0'f32),
    (-340.0'f32, 260.0'f32), (350.0'f32, 280.0'f32), (-420.0'f32, -340.0'f32),
    (410.0'f32, -360.0'f32), (15.0'f32, -480.0'f32), (20.0'f32, 620.0'f32)
  ]
  for i in 0 ..< NumBeacons:
    let (bx, bz) = beaconCoords[i]
    let by = terrainHeight(bx, bz)
    beacons[i].pos = Vector3(x: bx, y: by, z: bz)
    beacons[i].lit = false
    for b in 0 ..< 14:
      let ang = rng.rand(TAU)
      let h = rng.rand(1.5'f32 .. 10.5'f32)
      beacons[i].bricks.add(Vector3(x: cos(ang) * 2.55'f32, y: h, z: sin(ang) * 2.55'f32))

  var rings: array[NumRings, WindRing]
  for i in 0 ..< NumBeacons:
    let b = beacons[i].pos
    let dirLen = max(sqrt(b.x * b.x + b.z * b.z), 1.0'f32)
    let dx = b.x / dirLen
    let dz = b.z / dirLen
    let facingDeg = radToDeg(arctan2(dx, dz))
    for step in 0 ..< 3:
      let t = 0.28'f32 + step.float32 * 0.27'f32
      let rx = b.x * t
      let rz = b.z * t
      let ry = max(terrainHeight(rx, rz) + 14.0'f32, b.y + 10.0'f32)
      rings[i * 3 + step] = WindRing(
        pos: Vector3(x: rx, y: ry, z: rz),
        rotY: facingDeg,
        cooldown: 0.0'f32
      )

  var pos = Vector3(x: 0.0, y: 48.0, z: -25.0)
  var yaw = 0.0'f32
  var pitch = -0.04'f32
  var roll = 0.0'f32
  var speed = 34.0'f32
  var boostEnergy = 100.0'f32
  var litCount = 0
  var elapsed = 0.0'f32
  var started = false
  var trailL, trailR: array[20, Vector3]
  for k in 0 ..< 20:
    trailL[k] = pos; trailR[k] = pos
  var trailIdx = 0

  template resetRun() =
    pos = Vector3(x: 0.0, y: 48.0, z: -25.0)
    yaw = 0.0'f32; pitch = -0.04'f32; roll = 0.0'f32
    speed = 34.0'f32; boostEnergy = 100.0'f32
    litCount = 0; elapsed = 0.0'f32
    for bi in 0 ..< NumBeacons: beacons[bi].lit = false
    for ri in 0 ..< NumRings: rings[ri].cooldown = 0.0'f32
    for k in 0 ..< 20:
      trailL[k] = pos; trailR[k] = pos

  while not windowShouldClose():
    let dt = getFrameTime()
    let boostingNow = started and isKeyDown(Space) and boostEnergy > 0.0'f32
    if isAudioStreamProcessed(stream):
      fillAudioBuffer(audioBuf, if started: speed else: 22.0'f32, boostingNow, audioPhase)
      updateAudioStream(stream, audioBuf)

    if not started:
      yaw += 0.18'f32 * dt
      pos.x = sin(yaw) * 40.0'f32
      pos.z = cos(yaw) * 40.0'f32
      pos.y = max(terrainHeight(pos.x, pos.z) + 28.0'f32, 42.0'f32)
      if isKeyPressed(Enter) or isKeyPressed(Space):
        resetRun()
        started = true
    elif litCount == NumBeacons and isKeyPressed(Enter):
      resetRun()

    if started and litCount < NumBeacons:
      elapsed += dt

    if isKeyPressed(R):
      reset(towerModel)
      reset(glider)
      towerMesh = loadSvg3d("tower.3dsvg", Palette, lodScale = 1.25'f32)
      towerModel = loadModelFromMesh(towerMesh)
      towerModel.Model.materials[0].shader = stoneShader
      glider = loadSvg3dModel("glider.3dsvg", Palette, lodScale = 1.0'f32)
      gliderMats = buildGliderMaterials(gliderShader, glider.materialIds)
      reset(castleModel)
      castleMesh = loadSvg3d("castle.3dsvg", Palette, lodScale = 1.25'f32)
      castleModel = loadModelFromMesh(castleMesh)
      castleModel.Model.materials[0].shader = stoneShader
      colosseumMesh = loadSvg3d("sky_colosseum.3dsvg", Palette, lodScale = 1.25'f32)
      colosseumModel = loadModelFromMesh(colosseumMesh)
      colosseumModel.Model.materials[0].shader = stoneShader

    var targetRoll = 0.0'f32
    if started:
      if isKeyDown(W): pitch = clamp(pitch - 1.25'f32 * dt, -0.75'f32, 0.65'f32)
      if isKeyDown(S): pitch = clamp(pitch + 1.25'f32 * dt, -0.75'f32, 0.65'f32)
      if isKeyDown(A):
        yaw += 1.55'f32 * dt
        targetRoll = -0.55'f32
      if isKeyDown(D):
        yaw -= 1.55'f32 * dt
        targetRoll = 0.55'f32
      roll += (targetRoll - roll) * min(1.0'f32, 8.0'f32 * dt)

      speed -= sin(pitch) * 28.0'f32 * dt
      if isKeyDown(Space) and boostEnergy > 0.0'f32:
        speed += 42.0'f32 * dt
        boostEnergy = max(0.0'f32, boostEnergy - 35.0'f32 * dt)
      else:
        boostEnergy = min(100.0'f32, boostEnergy + (12.0'f32 + litCount.float32 * 2.5'f32) * dt)
      speed = clamp(speed, 22.0'f32, 85.0'f32)

      let moveFwd = Vector3(
        x: sin(yaw) * cos(pitch),
        y: sin(pitch),
        z: cos(yaw) * cos(pitch)
      )
      pos.x += moveFwd.x * speed * dt
      pos.y += moveFwd.y * speed * dt
      pos.z += moveFwd.z * speed * dt

      let groundY = terrainHeight(pos.x, pos.z) + 2.2'f32
      if pos.y < groundY:
        pos.y = groundY
        pitch = max(pitch, 0.12'f32)

      # 1. Soft "Leaf-Rustle" Pine Tree Collision
      for tr in treeTransforms:
        let tdx = pos.x - tr.pos.x
        let tdz = pos.z - tr.pos.z
        let maxR = 3.6'f32 * tr.scale
        if abs(tdx) < maxR and abs(tdz) < maxR:
          let rSq = tdx*tdx + tdz*tdz
          let th = pos.y - tr.pos.y
          if rSq < maxR * maxR and th > 0.2'f32 and th < 11.5'f32 * tr.scale:
            speed = 22.0'f32
            boostEnergy = max(0.0'f32, boostEnergy - 45.0'f32 * dt)
            let invD = 1.0'f32 / max(0.25'f32, sqrt(rSq))
            pos.x += tdx * invD * 12.0'f32 * dt
            pos.z += tdz * invD * 12.0'f32 * dt

      # 2. Fly-Through-Friendly Sky-Colosseum Collision (Beacons[5])
      let cBase = beacons[5].pos
      let cdx = pos.x - cBase.x
      let cdy = pos.y - (cBase.y - 1.5'f32)
      let cdz = pos.z - cBase.z
      let cRad = sqrt(cdx*cdx + cdz*cdz)
      if cRad < 48.0'f32 and cdy > -1.0'f32 and cdy < 35.0'f32:
        # Solid stone zones (arches & under-sanctuary airspace stay open!):
        let hitPlinth = (cRad < 29.5'f32 and cdy < 4.8'f32)
        let hitSeating = (cRad > 13.0'f32 and cRad < 21.0'f32 and cdy < 8.4'f32)
        let hitFloatingCore = (cRad < 5.6'f32 and cdy > 14.8'f32 and cdy < 32.5'f32)
        let hitCornerTower = (abs(cdx) > 15.0'f32 and abs(cdx) < 22.2'f32 and abs(cdz) > 15.0'f32 and abs(cdz) < 22.2'f32 and cdy < 30.5'f32)
        let inArchOpening = (abs(cdx) < 7.5'f32 or abs(cdz) < 7.5'f32) and (cdy < 14.0'f32)
        let hitOuterWall = (cRad > 20.2'f32 and cRad < 24.5'f32 and cdy < 21.2'f32 and not inArchOpening)

        if hitPlinth or hitSeating or hitFloatingCore or hitCornerTower or hitOuterWall:
          # Step back along incoming flight vector so you bounce cleanly off either side of a wall
          pos.x -= moveFwd.x * (speed * dt + 2.5'f32)
          pos.y -= moveFwd.y * (speed * dt + 1.5'f32)
          pos.z -= moveFwd.z * (speed * dt + 2.5'f32)
          pitch = max(pitch + 0.18'f32, 0.15'f32)
          speed = 22.0'f32
    let forward = Vector3(
      x: sin(yaw) * cos(pitch),
      y: sin(pitch),
      z: cos(yaw) * cos(pitch)
    )

    for i in 0 ..< NumBeacons:
      let isCitadel = (i == NumBeacons - 1)
      let isColosseum = (i == 5)
      let spireH = if isColosseum: 35.5'f32 elif isCitadel: 28.0'f32 else: 13.5'f32
      let topPos = Vector3(x: beacons[i].pos.x, y: beacons[i].pos.y + spireH, z: beacons[i].pos.z)
      let dx = pos.x - topPos.x
      let dy = pos.y - topPos.y
      let dz = pos.z - topPos.z
      if not beacons[i].lit and (dx*dx + dz*dz) < 225.0'f32 and dy > -16.0'f32 and dy < 65.0'f32:
        beacons[i].lit = true
        inc litCount
        boostEnergy = 100.0'f32
        speed = max(speed, 34.0'f32)
        synth.beaconTimer = 1.4'f32
        synth.beaconRoot = 440.0'f32 * pow(1.059463'f32, float32(litCount))

    for i in 0 ..< NumRings:
      if rings[i].cooldown > 0.0'f32:
        rings[i].cooldown -= dt
      else:
        let dx = pos.x - rings[i].pos.x
        let dy = pos.y - rings[i].pos.y
        let dz = pos.z - rings[i].pos.z
        if (dx*dx + dy*dy + dz*dz) < 36.0'f32:
          rings[i].cooldown = 5.0'f32
          speed = 74.0'f32
          boostEnergy = 100.0'f32
          pitch = max(pitch, 0.28'f32)
          synth.chimeTimer = 0.55'f32
          synth.chimeFreq = 523.25'f32


    let litRatio = litCount.float32 / NumBeacons.float32
    let rawCamX = pos.x - forward.x * 9.5'f32
    let rawCamZ = pos.z - forward.z * 9.5'f32
    let minCamY = terrainHeight(rawCamX, rawCamZ) + 2.5'f32
    let camPos = Vector3(
      x: rawCamX,
      y: max(pos.y + 3.2'f32 - forward.y * 4.0'f32, minCamY),
      z: rawCamZ
    )
    var cam = Camera3D(position: camPos, target: pos, up: Vector3(x: 0, y: 1, z: 0), fovy: clamp(56.0'f32 + (speed - 22.0'f32) * 0.28'f32, 56.0'f32, 76.0'f32), projection: Perspective)

    var beaconUniforms: array[NumBeacons, Vector4]
    for i in 0 ..< NumBeacons:
      beaconUniforms[i] = Vector4(
        x: beacons[i].pos.x, y: beacons[i].pos.y, z: beacons[i].pos.z,
        w: if beacons[i].lit: 1.0'f32 else: 0.0'f32
      )

    setShaderValue(terrainShader, tCamLoc, camPos)
    setShaderValue(terrainShader, tLitLoc, litRatio)
    setShaderValueV(terrainShader, tBeaconsLoc, beaconUniforms)
    setShaderValue(stoneShader, sCamLoc, camPos)
    setShaderValue(stoneShader, sLitLoc, litRatio)

    beginDrawing()
    let skyR = uint8(184.0 + 58.0 * litRatio)
    let skyG = uint8(209.0 + 0.0 * litRatio)
    let skyB = uint8(235.0 - 60.0 * litRatio)
    clearBackground(Color(r: skyR, g: skyG, b: skyB, a: 255))

    beginMode3D(cam)
    setShaderValue(terrainShader, tOffsetLoc, Vector3(x: 0, y: 0, z: 0))
    drawModel(outerTerrain.Model, Vector3(x: 0, y: -0.35'f32, z: 0), 1.0'f32, White)
    drawModel(terrain.Model, Vector3(x: 0, y: 0, z: 0), 1.0'f32, White)

    for i in 0 ..< NumBeacons:
      let bPos = beacons[i].pos
      setShaderValue(stoneShader, sOffsetLoc, bPos)
      let isCitadel = (i == NumBeacons - 1)
      let isColosseum = (i == 5)
      if isCitadel:
        drawModel(castleModel.Model, bPos, 1.0'f32, White)
      elif isColosseum:
        drawModel(colosseumModel.Model, Vector3(x: bPos.x, y: bPos.y - 1.5'f32, z: bPos.z), 1.0'f32, White)
      else:
        drawModel(towerModel.Model, bPos, 1.0'f32, White)

      let spireH = if isColosseum: 34.0'f32 elif isCitadel: 26.6'f32 else: 12.6'f32
      let top = Vector3(x: bPos.x, y: bPos.y + spireH, z: bPos.z)
      let pulse = 0.85'f32 + 0.15'f32 * sin(getTime().float32 * 4.5'f32 + float32(i))
      if beacons[i].lit:
        drawSphere(top, 1.35'f32 * pulse, Color(r: 255, g: 225, b: 120, a: 255))
        drawCylinder(top, 0.45'f32 * pulse, 1.1'f32 * pulse, 260.0'f32, 8, Color(r: 255, g: 235, b: 150, a: 95))
      else:
        drawSphere(top, 1.15'f32 * pulse, Color(r: 110, g: 215, b: 255, a: 255))
        drawCylinder(top, 0.25'f32, 0.65'f32, 180.0'f32, 8, Color(r: 110, g: 215, b: 255, a: 55))

    for i in 0 ..< NumRings:
      if rings[i].cooldown <= 0.0'f32:
        let pulse = 3.6'f32 + sin(elapsed * 5.0'f32 + i.float32) * 0.25'f32
        drawCircle3D(rings[i].pos, pulse, Vector3(x: 0, y: 1, z: 0), rings[i].rotY, White)
        drawCircle3D(rings[i].pos, 3.1'f32, Vector3(x: 0, y: 1, z: 0), rings[i].rotY, SkyBlue)
        drawCircle3D(rings[i].pos, 2.6'f32, Vector3(x: 0, y: 1, z: 0), rings[i].rotY, fade(Gold, 0.8'f32))

    for t in treeTransforms:
      let dx = t.pos.x - camPos.x
      let dz = t.pos.z - camPos.z
      if (dx*dx + dz*dz) < 302500.0'f32:
        drawModel(treeModel.Model, t.pos, t.scale, White)

    let rightVec = Vector3(x: cos(yaw) * cos(roll), y: sin(roll), z: -sin(yaw) * cos(roll))
    trailL[trailIdx] = Vector3(x: pos.x + rightVec.x * 1.95'f32, y: pos.y + rightVec.y * 1.95'f32, z: pos.z + rightVec.z * 1.95'f32)
    trailR[trailIdx] = Vector3(x: pos.x - rightVec.x * 1.95'f32, y: pos.y - rightVec.y * 1.95'f32, z: pos.z - rightVec.z * 1.95'f32)
    for k in 0 ..< 19:
      let i0 = (trailIdx + 20 - k) mod 20
      let i1 = (trailIdx + 19 - k) mod 20
      let alpha = (1.0'f32 - k.float32 / 19.0'f32) * 0.45'f32
      drawLine3D(trailL[i0], trailL[i1], fade(White, alpha))
      drawLine3D(trailR[i0], trailR[i1], fade(White, alpha))
    trailIdx = (trailIdx + 1) mod 20

    pushMatrix()
    translatef(pos.x, pos.y, pos.z)
    rotatef(radToDeg(yaw), 0.0'f32, 1.0'f32, 0.0'f32)
    rotatef(radToDeg(-pitch), 1.0'f32, 0.0'f32, 0.0'f32)
    rotatef(radToDeg(roll), 0.0'f32, 0.0'f32, 1.0'f32)

    drawGlider(glider, gliderMats, gliderShader, gSunLoc, gCamLoc, gOffsetLoc, gGlassLoc, sunDir, cam.position, pos)
    popMatrix()

    endMode3D()

    drawRectangle(440, 14, 400, 22, fade(Black, 0.35'f32))
    drawLine(640, 12, 640, 38, White)
    var nearestDist = 99999.0'f32
    for i in 0 ..< NumBeacons:
      if not beacons[i].lit:
        let dx = beacons[i].pos.x - pos.x
        let dz = beacons[i].pos.z - pos.z
        let dist2d = sqrt(dx * dx + dz * dz)
        if dist2d < nearestDist: nearestDist = dist2d
        let angTo = arctan2(dx, dz)
        var rel = angTo - yaw
        while rel > PI: rel -= TAU
        while rel < -PI: rel += TAU
        let cx = clamp(640 - int(rel * 130.0'f32), 446, 834)
        let markerCol = if i == NumBeacons - 1: Gold else: SkyBlue
        let dotSize = clamp(8.5'f32 - dist2d * 0.006'f32, 3.0'f32, 8.5'f32)
        drawCircle(cx.int32, 25, dotSize, markerCol)

    let agl = max(0, int(pos.y - terrainHeight(pos.x, pos.z)))
    let nearStr = if litCount < NumBeacons: &"{nearestDist.int}m" else: "DONE"
    drawText(&"BEACONS LIT: {litCount} / {NumBeacons}", 20, 18, 24, DarkGray)
    drawText(&"WIND BOOST: {boostEnergy.int}%  |  TIME: {elapsed:.1f}s", 20, 48, 18, DarkGray)
    drawText(&"ALTITUDE: {agl}m  |  NEAREST BEACON: {nearStr}", 20, 74, 18, DarkGray)
    drawText("WASD: Pitch & Turn  |  SPACE: Wind Boost  |  Fly over tower tops to ignite!", 20, 688, 18, DarkGray)

    if not started:
      drawRectangle(320, 220, 640, 210, fade(Black, 0.65'f32))
      drawText("BEACON OF THE VALLEY", 405, 250, 38, Gold)
      drawText("1.44 MB Procedural .3dsvg Edition", 460, 300, 20, SkyBlue)
      drawText("PRESS [SPACE] OR [ENTER] TO LAUNCH", 425, 360, 22, RayWhite)
    elif litCount == NumBeacons:
      drawRectangle(320, 250, 640, 190, fade(Black, 0.75'f32))
      drawText("VALLEY RESTORED!", 445, 280, 36, Gold)
      drawText(&"All 12 Great Beacons lit in {elapsed:.2f} seconds", 425, 335, 22, RayWhite)
      drawText("PRESS [ENTER] TO FLY AGAIN", 475, 385, 20, SkyBlue)

    drawFPS(1190, 18)
    endDrawing()

main()
