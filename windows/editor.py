import bpy
from pathlib import Path
from bpy_extras.io_utils import ImportHelper, ExportHelper

class ScanImport(bpy.types.Operator, ImportHelper):
    bl_idname = "scan.import_model"
    bl_label = "Import scan"
    filter_glob: bpy.props.StringProperty(default="*.usdz;*.usd;*.glb;*.gltf;*.obj;*.ply", options={"HIDDEN"})

    def execute(self, context):
        path = Path(self.filepath)
        ext = path.suffix.lower()
        if ext in {".glb", ".gltf"}:
            result = bpy.ops.import_scene.gltf(filepath=str(path))
        elif ext in {".usd", ".usdz"}:
            result = bpy.ops.wm.usd_import(filepath=str(path))
        elif ext == ".obj":
            result = bpy.ops.wm.obj_import(filepath=str(path))
        elif ext == ".ply":
            result = bpy.ops.wm.ply_import(filepath=str(path))
        else:
            self.report({"ERROR"}, "Choose a USDZ, GLB, glTF, OBJ or PLY model.")
            return {"CANCELLED"}
        return result

class ScanExport(bpy.types.Operator, ExportHelper):
    bl_idname = "scan.export_copy"
    bl_label = "Export textured GLB copy"
    filename_ext = ".glb"

    def invoke(self, context, event):
        self.filepath = "Edited-scan.glb"
        return super().invoke(context, event)

    def execute(self, context):
        return bpy.ops.export_scene.gltf(filepath=self.filepath, export_format="GLB")

class ScanPanel(bpy.types.Panel):
    bl_label = "LiDAR Editor"
    bl_idname = "VIEW3D_PT_lidar_editor"
    bl_space_type = "VIEW_3D"
    bl_region_type = "UI"
    bl_category = "LiDAR"

    def draw(self, context):
        ui = self.layout
        ui.operator("scan.import_model")
        mesh = context.active_object
        if mesh and mesh.type == "MESH":
            if mesh.mode == "OBJECT":
                ui.operator("object.mode_set", text="Select faces to trim").mode = "EDIT"
                ui.operator("object.mode_set", text="Paint model texture").mode = "TEXTURE_PAINT"
            elif mesh.mode == "EDIT":
                ui.operator("mesh.select_mode", text="Face selection").type = "FACE"
                ui.operator("wm.tool_set_by_id", text="Lasso select").name = "builtin.select_lasso"
                ui.operator("mesh.delete", text="Remove selected faces").type = "FACE"
            if mesh.mode != "OBJECT":
                ui.operator("object.mode_set", text="Finish editing").mode = "OBJECT"
        ui.operator("ed.undo", text="Undo")
        ui.operator("wm.save_as_mainfile", text="Save editable project")
        ui.operator("scan.export_copy")

for cls in (ScanImport, ScanExport, ScanPanel):
    bpy.utils.register_class(cls)

# The launcher opens a new factory-default process for each editing session.
for obj in list(bpy.context.scene.objects):
    bpy.data.objects.remove(obj, do_unlink=True)
for area in bpy.context.screen.areas:
    if area.type == "VIEW_3D":
        area.spaces.active.show_region_ui = True
        area.spaces.active.shading.color_type = "TEXTURE"
        for region in area.regions:
            if region.type == "UI" and hasattr(region, "active_panel_category"):
                try:
                    region.active_panel_category = "LiDAR"
                except (AttributeError, RuntimeError, TypeError):
                    pass
