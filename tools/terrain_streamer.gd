extends Node
class_name TerrainStreamer
# On-demand Terrain3D region (chunk) streaming.
#
# Regions live on disk as terrain_data/terrain3d_*.res. Only the regions
# within `load_radius` of the camera are kept in memory; the rest are
# freed. This keeps the GPU texture arrays small -> lower VRAM and
# higher FPS, at the cost of disk reads when crossing region borders.

@export var terrain: Terrain3D
@export var camera: Camera3D
@export_dir var data_directory: String = "res://terrain_data"
## Must match the region size the chunks on disk were saved with.
@export var region_size: int = 512
## Chebyshev radius in regions. 0 = only the current chunk, 1 = 3x3, ...
@export var load_radius: int = 1
## Seconds between streaming checks.
@export var update_interval: float = 0.25

var _available: Dictionary = {}            # Vector2i -> true (exists on disk)
var _accum: float = 0.0
var _last_center := Vector2i(0x7fffffff, 0x7fffffff)
var _ready_done: bool = false


func _ready() -> void:
	# region_size is not stored in the scene file, so enforce it here
	# to match the chunks on disk before any region is loaded.
	if terrain != null and terrain.get_region_size() != region_size:
		terrain.change_region_size(region_size)
	_scan_available()


func _scan_available() -> void:
	_available.clear()
	var d := DirAccess.open(data_directory)
	if d == null:
		push_error("TerrainStreamer: cannot open %s" % data_directory)
		return
	for f in d.get_files():
		if f.begins_with("terrain3d_") and f.ends_with(".res"):
			var core := f.substr(10, f.length() - 14)  # strip prefix + ".res"
			var parts := core.split("_")
			if parts.size() == 2:
				_available[Vector2i(int(parts[0]), int(parts[1]))] = true
	print("TerrainStreamer: %d region chunks found on disk" % _available.size())


func _process(delta: float) -> void:
	_accum += delta
	if not _ready_done:
		# Wait until Terrain3D.data exists, then do the first load now.
		if _stream(true):
			_ready_done = true
		return
	if _accum < update_interval:
		return
	_accum = 0.0
	_stream(false)


func _center() -> Vector2i:
	var src: Node3D = camera if camera else get_viewport().get_camera_3d()
	return terrain.data.get_region_location(src.global_position)


func _stream(force: bool) -> bool:
	if terrain == null or terrain.data == null:
		return false
	var src: Node3D = camera if camera else get_viewport().get_camera_3d()
	if src == null:
		return false

	var c := _center()
	if not force and c == _last_center:
		return true
	_last_center = c

	var desired: Dictionary = {}
	for dx in range(-load_radius, load_radius + 1):
		for dy in range(-load_radius, load_radius + 1):
			var loc := Vector2i(c.x + dx, c.y + dy)
			if _available.has(loc):
				desired[loc] = true

	# Free regions that are no longer needed. Snapshot the list first:
	# remove_regionl() mutates the live region collection.
	var loaded: Array = terrain.data.get_region_locations().duplicate()
	for loc in loaded:
		if not desired.has(loc):
			terrain.data.remove_regionl(loc, true)

	# Load regions that just came into range.
	for loc in desired.keys():
		if not terrain.data.has_region(loc):
			terrain.data.load_region(loc, data_directory, true)

	return true
