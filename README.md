



# GodotProximitySensor

A GPU-based 3D proximity & multi-ray sensor addon for **Godot 4** that measures **collision points**, **surface normals**, **distances**, and **surface colors** directly from rendered geometry—with **no physics colliders required**.

Works on **vertex-displaced shaders** (water waves, scrolling terrain, foliage, cloth), alpha-cutout materials, MultiMeshes, and dense visual geometry across **Forward+**, **Forward Mobile**, and **Compatibility (OpenGL)**.

<p align="center">
  <img src="demo/preview.gif" alt="GodotProximitySensor 6x6 multi-ray grid scanning scrolling vertex-displaced terrain">
</p>
<p align="center">
  <em>A single <code>ProximitySensor</code> casting a 6×6 tiled ray grid over a scrolling vertex-displaced terrain shader (zero physics colliders). Each pointer arrow aligns to the surface normal and matches the sampled terrain color.</em>
</p>

https://github.com/user-attachments/assets/6e1ed764-a86d-4b0c-b619-ea29a34ff3d8


---

## Highlights

- **Single-Camera Tiled Multi-Ray Grids:** Cast anywhere from `1×1` (single ray) up to `64×64` (`4,096` simultaneous rays) in **one GPU render pass**, using either:
  - **Orthogonal** parallel ray grids (terrain scanning, hovercraft/vehicle ground probes, buoyancy arrays, IK foot placement)
  - **Perspective** diverging cones & 2D/3D scanlines (LiDAR simulation, robotics, AI vision cones)
- **Zero-Stall Async Compute Pipeline (Forward+ & Forward Mobile):** Uses a shared `CompositorEffect` compute shader and non-blocking `RenderingDevice.buffer_get_data_async()` (48 bytes per ray, full 32-bit float precision, no in-scene overlay mesh).
- **Full Cross-Renderer Support:**
  | Renderer | Backend | Depth Precision | Normals | Readback |
  | :--- | :--- | :--- | :--- | :--- |
  | **Forward+** | `CompositorEffect` Compute | 32-bit float | `normal_roughness` (zero-bias decoded) or 3×3 depth-reconstructed | Non-blocking async (`buffer_get_data_async`) |
  | **Forward Mobile** | `CompositorEffect` Compute | 32-bit float | Edge-aware 3×3 depth-reconstructed | Non-blocking async (`buffer_get_data_async`) |
  | **Compatibility (OpenGL)** | Tiled `overlay.gdshader` | 24-bit error-tolerant (16.7M levels) | Edge-aware 3×3 depth-reconstructed | Frame post-draw (`SubViewport`) |
- **GPU-Instanced Debug Visualizer:** Renders 1 to 4,096 rays in 5 batched `MultiMeshInstance3D` draw calls, with per-ray hit/miss coloring, hit-color-matched normal pointers, and a seamless black outline for contrast against matching backgrounds.
- **Tested on Godot 4.8** (compatible with Godot 4.4–4.8+).

---

## Why GPU Sensing vs. CPU `RayCast3D`?

| Capability | GPU `ProximitySensor` | CPU `RayCast3D` |
| :--- | :---: | :---: |
| Detects GPU vertex-displaced shaders (waves, terrain, grass) | Yes | No |
| Detects alpha-tested cutouts & visual-only meshes (no colliders) | Yes | No |
| Samples rendered surface color (textures, splatmaps, shaders) | Yes | Manual UV lookup only |
| Captures normal-map & smooth-shaded normals (Forward+) | Yes | Flat collider face only |
| Scales to 64–1,024+ rays in a single grid | 1 render pass | Linear CPU physics cost |
| Zero-latency hitscan & collider `Node` reference | 1–2 frame async latency | Instant + returns `Object` |

Use CPU `RayCast3D` for instant gameplay hitscan and physics body identification; use `ProximitySensor` for shader-driven worlds, color/material sensing, buoyancy, terrain profiling, and simulated LiDAR/depth sensors.

---

## Installation

1. Copy the `addons/proximity_sensor` folder into your Godot project's `res://addons/` directory.
2. Open **Project → Project Settings → Plugins** and enable **Proximity Sensor**.
3. Add a **`ProximitySensor`** node anywhere in your 3D scene.

### Try the Included Demo

Copy `demo/` into your project (or open `res://demo/terrain_demo.tscn` directly) to see a live `6×6` multi-ray grid scanning a scrolling 4-octave fBM vertex-displaced terrain shader inside the 3D editor or with **F6**.

---

## Usage

### Single-Ray Mode (`grid_size = Vector2i(1, 1)`)

```gdscript
func _process(_delta: float) -> void:
	if $ProximitySensor.is_colliding():
		var point: Vector3 = $ProximitySensor.get_collision_point()
		var normal: Vector3 = $ProximitySensor.get_collision_normal()
		var color: Color = $ProximitySensor.get_collision_color()
		var distance: float = $ProximitySensor.get_collision_distance()
```

Or connect reactively via signal:

```gdscript
$ProximitySensor.collision_updated.connect(func(point, normal, color, distance, colliding):
	if colliding:
		print("Hit at ", point, " | normal=", normal, " | color=", color)
)
```

> **Note:** `get_collision_point()`, `get_collision_normal()`, and `get_collision_color()` return `null` when `enabled` is `false` or not colliding. The raw properties `last_collision_point`, `last_collision_normal`, `last_collision_color`, `last_distance`, and `last_is_colliding` always store the most recent sample.

### On-Demand Casting (`enabled = false` or Manual Snapshot)

```gdscript
var results: Array = await $ProximitySensor.cast()
var point: Vector3 = results[ProximitySensor.COLLISION_POINT_ID]
var normal: Vector3 = results[ProximitySensor.COLLISION_NORMAL_ID]
var color: Color = results[ProximitySensor.COLLISION_COLOR_ID]
var distance: float = results[ProximitySensor.DISTANCE_ID]
var hit: bool = $ProximitySensor.last_is_colliding
```

### Multi-Ray Grid & LiDAR Mode (`grid_size = Vector2i(cols, rows)`)

```gdscript
@onready var sensor: ProximitySensor = $ProximitySensor

func _ready() -> void:
	# 8x8 parallel terrain scanner:
	sensor.projection_mode = ProximitySensor.ProjectionMode.ORTHOGONAL
	sensor.grid_size = Vector2i(8, 8)
	sensor.sensor_size = 2.5

	# Or a 16x1 horizontal perspective LiDAR scanline:
	# sensor.projection_mode = ProximitySensor.ProjectionMode.PERSPECTIVE
	# sensor.grid_size = Vector2i(16, 1)
	# sensor.fov = 90.0

func _process(_delta: float) -> void:
	if not sensor.get_any_colliding():
		return

	var closest := sensor.get_closest_hit_index()
	var nearest_point: Vector3 = sensor.collision_points[closest]
	var nearest_dist: float = sensor.collision_distances[closest]

	# Flat row-major packed arrays (index = y * grid_size.x + x):
	for i in sensor.get_ray_count():
		if sensor.is_ray_colliding(i):
			var pt: Vector3 = sensor.collision_points[i]
			var n: Vector3 = sensor.collision_normals[i]
			var col: Color = sensor.collision_colors[i]
```

Or await an entire grid snapshot on demand:

```gdscript
var grid: Dictionary = await sensor.cast_all()
# Keys: "points" (PackedVector3Array), "normals" (PackedVector3Array),
#       "colors" (PackedColorArray), "distances" (PackedFloat32Array),
#       "hits" (PackedByteArray), "grid_size" (Vector2i)
```

---

## Inspector Reference

### Core
- **`enabled`** — Enables automatic captures. When `false`, `_process()` and internal viewport rendering are completely paused (use `await cast()` / `await cast_all()` manually).
- **`target_position`** — Local ray target vector (works like `RayCast3D`).
- **`cull_mask`** — 3D visual render layers included in sensor detection.

### Multi-Ray Grid
- **`grid_size`** — Tiled ray count `Vector2i(columns, rows)` from `(1, 1)` up to `(64, 64)`.
- **`projection_mode`** — `ORTHOGONAL` (parallel grid) or `PERSPECTIVE` (diverging cone / LiDAR fan).
- **`sensor_size`** — Width/height in meters along the dominant grid axis (`ORTHOGONAL` mode).
- **`fov`** — Field of view in degrees along the dominant grid axis (`PERSPECTIVE` mode).

### Sensor Options
- **`normal_source`** —
  - `AUTO`: Uses Forward+ `normal_roughness` when available, falling back to 3×3 depth reconstruction on Mobile/Compatibility.
  - `DEPTH_RECONSTRUCTED`: Always computes geometric normals from the 32-bit depth neighborhood (ideal for vertex-displaced shaders that don't recompute `NORMAL`, and skips the Forward+ normal-roughness pre-pass).
- **`update_interval`** — Seconds between automatic captures (`0.0` = every frame).
- **`async_readback`** — Non-blocking GPU readback on Forward+/Mobile (`true` recommended).
- **`unshaded_capture`** — Renders the sensor viewport unshaded for faster capture and pure albedo sampling (`true` by default; disable to sample lit/shaded scene colors).

### Debug Visualizer
- **`Visualize`** — `Always`, `Editor&Debug(Visible Collision Shapes)`, `Editor`, or `Disabled`.
- **`Visualization_Thickness`** — Gizmo thickness scale (unclamped `>= 1.0`).
- **`show_normal_arrows`** — Toggles surface normal pointers.
- **`pointer_use_hit_color`** — Colors each pointer with its sampled hit color (default `true`), outlined in black for visibility against matching surfaces.
- **`visualization_layer`** — Render layer reserved for debug meshes (excluded automatically from the sensor camera).
- **`ray_color` / `ray_hit_color` / `pointer_color`** — Custom gizmo colors.

---

## License

[MIT License](LICENSE) — Copyright (c) dwarfses
