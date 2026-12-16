# GodotProximitySensor

A GPU-based 3D proximity & multi-ray sensor addon for **Godot 4** that measures **collision points**, **surface normals**, **distances**, and **surface colors** directly from rendered geometry—with **no physics colliders required**.

Works on **vertex-displaced shaders** (water waves, scrolling terrain, foliage, cloth), alpha-cutout materials, MultiMeshes, and dense visual geometry across **Forward+**, **Forward Mobile**, and **Compatibility (OpenGL)**.

<p align="center">
  <img alt="GodotProximitySensor 8x8 multi-ray grid scanning scrolling vertex-displaced terrain" src="https://github.com/user-attachments/assets/47c02886-2450-419a-a521-3862e2d027fd" />
</p>
<p align="center">
  <em>A single <code>ProximitySensor</code> casting an 8×8 tiled ray grid over a scrolling vertex-displaced terrain shader</em>
</p>
<p align="center">
<img alt="endless_terrain_rolling_ball" src="https://github.com/user-attachments/assets/151e8842-6234-41ef-a96d-9250fb425535" />
</p>
<p align="center">
  <em>A single <code>ProximitySensor</code> casting a 3×3 tiled ray grid over an endless vertex-displaced terrain shader (zero manual colliders) and generating a live <strong>Collision Blanket</strong> underneath a rolling <code>RigidBody3D</code> ball.</em>
</p>

https://github.com/user-attachments/assets/6e1ed764-a86d-4b0c-b619-ea29a34ff3d8


---

## Highlights

- **Single-Camera Tiled Multi-Ray Grids:** Cast anywhere from `1×1` (single ray) up to `64×64` (`4,096` simultaneous rays) in **one GPU render pass**, using either:
  - **Orthogonal** parallel ray grids (terrain scanning, hovercraft/vehicle ground probes, buoyancy arrays, IK foot placement)
  - **Perspective** diverging cones & 2D/3D scanlines (LiDAR simulation, robotics, AI vision cones)
- **Dual-Pass Zero-Stall GPU Compute Pipeline (Forward+ & Forward Mobile):** Uses a shared `CompositorEffect` with two compute passes and a single non-blocking `RenderingDevice.buffer_get_data_async()` readback (full 32-bit float precision, no in-scene overlay mesh):
  - **Pass 1:** Extracts ray hits, world-space positions, normals, distances, and sRGB colors directly into a packed Struct-of-Arrays GPU buffer.
  - **Pass 2:** Builds and atomically compacts the **Collision Blanket** collision triangles (`PER_VERTEX` / `PER_FACE`) and wireframe edges directly on the GPU, unpacked into Godot `Packed*Array`s via zero-loop C++ bulk slicing (`~0.20 ms` CPU time for `64×64` = `4,096` rays / `16,384` triangles, 100% pure GDScript).
- **Full Cross-Renderer Support:**
  | Renderer | Backend | Depth Precision | Normals | Collision Blanket | Readback |
  | :--- | :--- | :--- | :--- | :--- | :--- |
  | **Forward+** | Dual-Pass `CompositorEffect` Compute | 32-bit float | `normal_roughness` (zero-bias decoded) or 3×3 depth-reconstructed | **GPU Compute** (zero-loop C++ unpack) | Non-blocking async (`buffer_get_data_async`) |
  | **Forward Mobile** | Dual-Pass `CompositorEffect` Compute | 32-bit float | Edge-aware 3×3 depth-reconstructed | **GPU Compute** (zero-loop C++ unpack) | Non-blocking async (`buffer_get_data_async`) |
  | **Compatibility (OpenGL)** | Tiled `overlay.gdshader` | 24-bit error-tolerant (16.7M levels) | Edge-aware 3×3 depth-reconstructed | CPU GDScript fallback | Frame post-draw (`SubViewport`) |
- **Dynamic Physics Collision Blanket (Per Vertex / Per Face):** Optionally drapes a watertight `ConcavePolygonShape3D` on a stationary world-space `StaticBody3D` (`top_level = true` at `Transform3D.IDENTITY`), updated **post-physics** (deferred from `_physics_process`) with automatic sleeping-body wake so rolling `RigidBody3D` objects ride smoothly over moving sensors or animated vertex-displaced terrain without "carpet-pull" impulses.
- **GPU-Instanced Debug Visualizer:** Renders 1 to 4,096 rays in 5 batched `MultiMeshInstance3D` draw calls (plus a zero-loop `ArrayMesh` wireframe for the Collision Blanket), with per-ray hit/miss coloring, hit-color-matched normal pointers with seamless black outlines, and an optional Collision Blanket wireframe overlay.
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

### Try the Included Demos

Open this repository's `project.godot` in Godot 4.8 and press **F5** for the ball demo. If you installed the addon in another project, copy `demo/` into its root and press **F6** on either scene.
- **`res://demo/endless_ball_demo.tscn`** — Stationary endless GPU vertex-displaced terrain with a keyboard-controllable rolling ball (`WASD`/Arrows, `Space` to jump, `1`/`2` or `M` to toggle **Per Vertex** Triangle vs **Per Face** Square Collision Blanket).
- **`res://demo/terrain_demo.tscn`** — Scrolling 4-octave fBM vertex-displaced terrain patch scanned by a live `8×8` multi-ray grid.

---

## Running the tests

From the repository root, import the project once and run the sensor tests.

```sh
godot --headless --import
godot --headless --script tests/sensor_test.gd
```

Headless tests use synthetic readback data. Automatic rendering is paused under the dummy renderer and manual casts return a miss. To check live rendering, run the same test with a display and a selected renderer.

```sh
godot --rendering-method forward_plus --script tests/sensor_test.gd
godot --rendering-method mobile --script tests/sensor_test.gd
godot --rendering-method gl_compatibility --script tests/sensor_test.gd
```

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

Use `cast_all()` to save an independent snapshot. Later captures and grid changes leave its arrays unchanged.

```gdscript
var grid: Dictionary = await sensor.cast_all()
# Keys: "points" (PackedVector3Array), "normals" (PackedVector3Array),
#       "colors" (PackedColorArray), "distances" (PackedFloat32Array),
#       "hits" (PackedByteArray), "grid_size" (Vector2i)
```

### Dynamic Collision Blanket (Rolling Bodies on GPU Shaders)

```gdscript
sensor.grid_size = Vector2i(9, 9)
sensor.sensor_size = 3.2
sensor.generate_collision_blanket = true
# PER_VERTEX (Triangle) or PER_FACE (Square):
sensor.collision_blanket_mode = ProximitySensor.CollisionBlanketMode.PER_VERTEX
sensor.show_collision_blanket = true
```

> **Important tip:** Put dynamic physics objects that roll on the Collision Blanket (e.g. a ball or player mesh) on a different visual render layer (such as Layer 2) than the sensor's `cull_mask` (Layer 1), so the sensor samples the terrain underneath instead of the ball's own surface.

---

## Inspector Reference

### Core
- **`enabled`** — Enables automatic captures. When `false`, `_process()` and internal viewport rendering are completely paused (use `await cast()` / `await cast_all()` manually).
- **`target_position`** — Local ray target vector (works like `RayCast3D`).
- **`cull_mask`** — 3D visual render layers included in sensor detection.

### Multi-Ray Grid
- **`grid_size`** — Tiled ray count `Vector2i(columns, rows)` from `(1, 1)` up to `(64, 64)`.
- **`projection_mode`** — `ORTHOGONAL` (parallel grid) or `PERSPECTIVE` (diverging cone / LiDAR fan).
- **`sensor_size`** — Width/height in meters along the dominant grid axis (`ORTHOGONAL` mode, defaults to `2.5 m`; hidden and reset to `0.005 m` in `PERSPECTIVE` mode).
- **`fov`** — Field of view in degrees along the dominant grid axis (shown only in `PERSPECTIVE` mode).

### Sensor Options
- **`normal_source`** —
  - `AUTO`: Uses Forward+ `normal_roughness` when available, falling back to 3×3 depth reconstruction on Mobile/Compatibility.
  - `DEPTH_RECONSTRUCTED`: Always computes geometric normals from the 32-bit depth neighborhood (ideal for vertex-displaced shaders that don't recompute `NORMAL`, and skips the Forward+ normal-roughness pre-pass).
- **`update_interval`** — Seconds between automatic captures (`0.0` = every frame).
- **`async_readback`** — Non-blocking GPU readback on Forward+/Mobile (`true` recommended).
- **`unshaded_capture`** — Renders the sensor viewport unshaded for faster capture and pure albedo sampling (`true` by default; disable to sample lit/shaded scene colors).

### Collision Blanket
- **`generate_collision_blanket`** — Builds and updates a world-space `StaticBody3D` + `ConcavePolygonShape3D` draped over ray hits, updated post-physics so bodies stay stable with zero carpet-pull velocity.
- **`collision_blanket_mode`** —
  - `PER_VERTEX`: Watertight normal-curved **triangle** mesh (Phong/Hermite tangent projection per `2×2` ray cell).
  - `PER_FACE`: Single connected watertight **square**-face mesh centered on each ray hit point, driven by each hit's height and normal (works even for `1×1`).
- **`collision_blanket_layer` / `collision_blanket_mask` / `collision_blanket_physics_material`** — Physics settings applied to the generated `StaticBody3D`.
- **`collision_blanket_max_edge_length`** — Optional discontinuity cutoff in meters (`0.0` = connect all hitting neighbors; `> 0.0` skips triangles bridging large gaps).
- **`collision_blanket_backface`** — Enables `ConcavePolygonShape3D.backface_collision` (`false` by default; triangles are automatically CW front-face oriented).

### Debug Visualizer
- **`Visualize`** — `Always`, `Editor&Debug(Visible Collision Shapes)`, `Editor` (default), or `Disabled`.
- **`Visualization_Thickness`** — Gizmo thickness scale (unclamped `>= 1.0`).
- **`show_normal_arrows`** — Toggles surface normal pointers.
- **`show_collision_blanket`** — Draws a wireframe preview of the generated Collision Blanket on `visualization_layer` (default `true`, only active when `generate_collision_blanket` is enabled).
- **`pointer_use_hit_color`** — Colors each pointer with its sampled hit color (default `true`), outlined in black for visibility against matching surfaces.
- **`visualization_layer`** — Render layer reserved for debug meshes (excluded automatically from the sensor camera).
- **`ray_color` / `ray_hit_color` / `pointer_color` / `collision_blanket_color`** — Custom gizmo colors.

---

## License

[MIT License](LICENSE) — Copyright (c) dwarfses
