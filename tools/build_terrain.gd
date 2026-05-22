extends SceneTree
# One-shot builder: loads the EXR heightmap into Terrain3D, assigns a
# temporary placeholder texture, and writes everything as EXTERNAL .res
# files (chunked region system) WITHOUT embedding data into the scene.
#
# Run headless:
#   godot --headless --path . --script res://tools/build_terrain.gd

const HEIGHTMAP_PATH := "res://heightmaps/yarimada_16bit.exr"
const DATA_DIR       := "res://terrain_data"
const ASSETS_DIR     := "res://assets"
const ALBEDO_PATH    := "res://assets/temp_albedo.res"
const ASSETS_PATH    := "res://assets/terrain3d_assets.res"
const MATERIAL_PATH  := "res://assets/terrain3d_material.res"
const SCENE_PATH     := "res://main.tscn"

# --- User requirements -------------------------------------------------
const MAP_METERS  := 2000.0   # 2 km x 2 km world extent
const MAX_HEIGHT  := 200.0    # peak elevation in meters
const REGION_SIZE := 512      # chunk/region pixel size (chunk system)
# -----------------------------------------------------------------------


func _initialize() -> void:
	_run()


func _run() -> void:
	var code := 0
	if not await _build():
		code = 1
	quit(code)


func _build() -> bool:
	# 1. Load the EXR heightmap straight off disk (no import pipeline).
	var abs_path := ProjectSettings.globalize_path(HEIGHTMAP_PATH)
	var img := Image.load_from_file(abs_path)
	if img == null:
		push_error("Cannot load heightmap: %s" % abs_path)
		return false

	var w := img.get_width()
	var h := img.get_height()
	print("Heightmap loaded: %dx%d  fmt=%d" % [w, h, img.get_format()])

	# 2. Normalize the red channel to 0..1 so the peak maps exactly to
	#    MAX_HEIGHT regardless of the source EXR's value range.
	var hmin :=  INF
	var hmax := -INF
	for y in h:
		for x in w:
			var v := img.get_pixel(x, y).r
			hmin = minf(hmin, v)
			hmax = maxf(hmax, v)
	var rng := hmax - hmin
	if rng <= 0.0:
		rng = 1.0
	print("Source height range: min=%f max=%f" % [hmin, hmax])

	var hmap := Image.create(w, h, false, Image.FORMAT_RF)
	for y in h:
		for x in w:
			var n := (img.get_pixel(x, y).r - hmin) / rng
			hmap.set_pixel(x, y, Color(n, 0.0, 0.0, 1.0))

	# 3. Scene root + Terrain3D node. Add to tree and let it initialize.
	var world := Node3D.new()
	world.name = "World"
	var terrain := Terrain3D.new()
	terrain.name = "Terrain3D"
	world.add_child(terrain)
	root.add_child(world)

	# Terrain3D creates its Terrain3DData in _ready / first frames.
	for i in 5:
		await process_frame

	terrain.change_region_size(REGION_SIZE)
	# 1254 px must span 2000 m -> meters per vertex.
	terrain.vertex_spacing = MAP_METERS / float(w)
	# External, chunked storage. Nothing is embedded in the scene.
	terrain.data_directory = DATA_DIR

	for i in 3:
		await process_frame

	if terrain.data == null:
		push_error("Terrain3D data failed to initialize")
		return false

	# 4. Import heightmap. import_images([height, control, color], ...)
	#    final height = offset + value * scale -> 0 .. MAX_HEIGHT
	terrain.data.import_images([hmap, null, null], Vector3.ZERO, 0.0, MAX_HEIGHT)
	for i in 3:
		await process_frame

	var hr: Vector2 = terrain.data.get_height_range()
	print("Imported height range: %s  regions=%d" % [hr, terrain.data.get_region_count()])

	# 5. Persist regions as separate .res chunk files in DATA_DIR.
	var abs_dir := ProjectSettings.globalize_path(DATA_DIR)
	if not DirAccess.dir_exists_absolute(abs_dir):
		DirAccess.make_dir_recursive_absolute(abs_dir)
	terrain.data.save_directory(DATA_DIR)
	for i in 3:
		await process_frame
	print("Regions written to %s" % DATA_DIR)

	# 6. Temporary placeholder texture (checkerboard) as texture asset 0.
	var tex_img := Image.create(256, 256, false, Image.FORMAT_RGBA8)
	for y in 256:
		for x in 256:
			var even := ((x / 32 + y / 32) % 2) == 0
			tex_img.set_pixel(x, y, Color(0.45, 0.55, 0.35) if even else Color(0.32, 0.40, 0.25))
	tex_img.generate_mipmaps()
	var abs_assets := ProjectSettings.globalize_path(ASSETS_DIR)
	if not DirAccess.dir_exists_absolute(abs_assets):
		DirAccess.make_dir_recursive_absolute(abs_assets)
	# Save the placeholder as an external resource so Terrain3D sees it
	# as a file-backed texture (avoids "not connected to a file").
	var placeholder := ImageTexture.create_from_image(tex_img)
	if ResourceSaver.save(placeholder, ALBEDO_PATH) != OK:
		push_error("Failed to save placeholder texture")
		return false
	placeholder = load(ALBEDO_PATH)

	var tex_asset := Terrain3DTextureAsset.new()
	tex_asset.name = "temp_placeholder"
	tex_asset.id = 0
	tex_asset.albedo_texture = placeholder

	var assets := Terrain3DAssets.new()
	assets.set_texture(0, tex_asset)
	if assets.save(ASSETS_PATH) != OK:
		push_error("Failed to save assets")
		return false
	terrain.assets = load(ASSETS_PATH)
	for i in 2:
		await process_frame

	# Free the build-phase terrain (it holds all 9 regions in memory).
	root.remove_child(world)
	world.free()
	for i in 2:
		await process_frame

	# 7. Compose the runtime scene tuned for MAXIMUM FPS.
	#    Terrain3D draws a fixed-cost clipmap whose cost is independent of
	#    how many regions are loaded, so all chunks load once via
	#    data_directory (no streaming, no per-frame texture-array rebuilds).
	var scene_root := Node3D.new()
	scene_root.name = "World"

	var rt := Terrain3D.new()
	rt.name = "Terrain3D"
	scene_root.add_child(rt)
	root.add_child(scene_root)
	for i in 5:
		await process_frame

	rt.change_region_size(REGION_SIZE)
	rt.vertex_spacing = MAP_METERS / float(w)  # ~1.5949, locks 2 km extent

	# Cheap material: FLAT background (no procedural noise), no dual scaling.
	# Saved EXTERNAL and re-loaded so it serializes as an ExtResource
	# instead of an embedded sub-resource with a NoiseTexture2D.
	var mat := Terrain3DMaterial.new()
	mat.world_background = 1   # FLAT (NONE=0, FLAT=1, NOISE=2)
	mat.dual_scaling = false
	mat.auto_shader = true
	mat.texture_filtering = 0  # LINEAR
	if ResourceSaver.save(mat, MATERIAL_PATH) != OK:
		push_error("Failed to save material")
		return false
	rt.material = load(MATERIAL_PATH)
	rt.assets = load(ASSETS_PATH)

	# FPS levers: kill shadows, GI and collision; fewer LODs; tight cull.
	rt.cast_shadows = 0     # RenderingServer.SHADOW_CASTING_SETTING_OFF
	rt.gi_mode = 0          # GeometryInstance3D.GI_MODE_DISABLED
	rt.collision_mode = 0   # Terrain3DCollision.DISABLED
	rt.mesh_lods = 5
	rt.cull_margin = 16.0

	# Load all regions ONCE (set last, after final config).
	rt.data_directory = DATA_DIR
	for i in 5:
		await process_frame
	if rt.data == null or rt.data.get_region_count() != 9:
		push_error("Expected 9 regions loaded, got %s" % [
			rt.data.get_region_count() if rt.data else "no data"])
		return false
	print("Runtime terrain: %d regions loaded once (no streaming)" % rt.data.get_region_count())

	var cam := Camera3D.new()
	cam.name = "Camera3D"
	cam.current = true
	cam.far = 4000.0
	cam.set_script(load("res://tools/fly_camera.gd"))
	scene_root.add_child(cam)
	cam.position = Vector3(MAP_METERS * 0.5, MAX_HEIGHT * 2.0, MAP_METERS * 0.5 + 900.0)
	cam.look_at(Vector3(MAP_METERS * 0.5, 0.0, MAP_METERS * 0.5))

	var sun := DirectionalLight3D.new()
	sun.name = "Sun"
	sun.rotation_degrees = Vector3(-45.0, -30.0, 0.0)
	sun.shadow_enabled = false
	scene_root.add_child(sun)

	var env := Environment.new()
	env.background_mode = Environment.BG_SKY
	env.sky = Sky.new()
	env.sky.sky_material = ProceduralSkyMaterial.new()
	var we := WorldEnvironment.new()
	we.name = "WorldEnvironment"
	we.environment = env
	scene_root.add_child(we)

	# 8. Pack the scene. Region data loads from DATA_DIR at startup;
	#    material + assets stay EXTERNAL (ExtResource).
	for child in scene_root.get_children():
		child.owner = scene_root
	var packed := PackedScene.new()
	if packed.pack(scene_root) != OK:
		push_error("Failed to pack scene")
		return false
	if ResourceSaver.save(packed, SCENE_PATH) != OK:
		push_error("Failed to save scene")
		return false

	print("Scene saved: %s" % SCENE_PATH)
	print("DONE")
	return true
