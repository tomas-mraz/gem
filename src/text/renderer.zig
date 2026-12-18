//! Vulkan side of text rendering: uploads the MSDF atlas, owns the text
//! pipeline and per-swap-image instance buffers, and records instanced glyph
//! draws into a render pass owned by the caller (so text can be composed
//! with any other gem renderer).
//!
//! Lifecycle mirrors gem.Renderer:
//!   createOnce   — atlas texture, descriptor set, pipeline layout
//!   createSized  — pipeline for the caller's render pass, instance buffers
//!   record       — inside the render pass, once per frame

const std = @import("std");
const ash = @import("ash");
const vk = ash.vk;

const FontAtlas = @import("atlas.zig").FontAtlas;
const GlyphInstance = @import("layout.zig").GlyphInstance;

const vert_spv align(@alignOf(u32)) = @embedFile("shaders/text.vert.spv").*;
const frag_spv align(@alignOf(u32)) = @embedFile("shaders/text.frag.spv").*;

pub const Mat4 = ash.math.Mat4;

pub const Outline = struct {
    /// Outline width in em. Limited by the atlas distance range to a bit
    /// less than px_range / (2 * em_size) em (≈ 0.07 em with the defaults).
    width: f32 = 0,
    color: [4]u8 = .{ 0, 0, 0, 255 },
};

/// One batch of glyphs drawn with one transform.
pub const Draw = struct {
    instances: []const GlyphInstance,
    /// Layout space -> clip space (see screenTransform for 2D text).
    transform: Mat4,
    outline: Outline = .{},
};

const PushConstants = extern struct {
    transform: [16]f32,
    outline_color: [4]f32,
    /// x: atlas px range, y: outline width (normalized), z: sRGB target
    params: [4]f32,
};

const initial_capacity: usize = 1024;

const InstanceBuffer = struct {
    buffer: vk.Buffer = .null,
    memory: vk.DeviceMemory = .null,
    mapped: [*]GlyphInstance = undefined,
    capacity: usize = 0,

    fn create(manager: *const ash.Manager, capacity: usize) !InstanceBuffer {
        const device = manager.device orelse return error.DeviceNotInitialized;
        var self: InstanceBuffer = .{ .capacity = capacity };
        errdefer self.destroy(device);

        self.buffer = try device.createBuffer(&.{
            .size = capacity * @sizeOf(GlyphInstance),
            .usage = .{ .vertex_buffer = true },
            .sharing_mode = .exclusive,
        }, null);
        const requirements = device.getBufferMemoryRequirements(self.buffer);
        self.memory = try manager.allocate(requirements, .{ .host_visible = true, .host_coherent = true });
        try device.bindBufferMemory(self.buffer, self.memory, 0);
        const ptr = try device.mapMemory(self.memory, 0, vk.WHOLE_SIZE, .{});
        self.mapped = @ptrCast(@alignCast(ptr));
        return self;
    }

    fn destroy(self: *InstanceBuffer, device: vk.DeviceProxy) void {
        if (self.memory != .null) {
            device.unmapMemory(self.memory);
            device.freeMemory(self.memory, null);
            self.memory = .null;
        }
        if (self.buffer != .null) {
            device.destroyBuffer(self.buffer, null);
            self.buffer = .null;
        }
        self.capacity = 0;
    }
};

pub const TextRenderer = struct {
    allocator: std.mem.Allocator,

    manager: ?*const ash.Manager = null,
    device: ?vk.DeviceProxy = null,

    texture: ash.ImageResource = .{},
    em_size: f32 = 0,
    px_range: f32 = 0,

    set_layout: vk.DescriptorSetLayout = .null,
    descriptor_pool: vk.DescriptorPool = .null,
    descriptor_set: vk.DescriptorSet = .null,
    pipeline_layout: vk.PipelineLayout = .null,

    pipeline: vk.Pipeline = .null,
    frames: []InstanceBuffer = &.{},
    srgb_target: bool = false,

    pub fn init(allocator: std.mem.Allocator) TextRenderer {
        return .{ .allocator = allocator };
    }

    pub fn createOnce(self: *TextRenderer, session: *ash.Session, atlas: *const FontAtlas) !void {
        const manager = &session.manager.?;
        const device = manager.device orelse return error.DeviceNotInitialized;
        self.manager = manager;
        self.device = device;
        errdefer self.destroyOnce();

        self.em_size = atlas.em_size;
        self.px_range = atlas.px_range;
        self.texture = try ash.createTextureFromRgba(manager, &session.cmd_ctx.?, atlas.width, atlas.height, atlas.pixels, .{
            .format = .r8g8b8a8_unorm, // distances, not colors: never sRGB
            .address_mode_u = .clamp_to_edge,
            .address_mode_v = .clamp_to_edge,
            .address_mode_w = .clamp_to_edge,
        });

        const binding = vk.DescriptorSetLayoutBinding{
            .binding = 0,
            .descriptor_type = .combined_image_sampler,
            .descriptor_count = 1,
            .stage_flags = .{ .fragment = true },
        };
        self.set_layout = try device.createDescriptorSetLayout(&.{
            .binding_count = 1,
            .p_bindings = @ptrCast(&binding),
        }, null);

        const pool_size = vk.DescriptorPoolSize{ .type = .combined_image_sampler, .descriptor_count = 1 };
        self.descriptor_pool = try device.createDescriptorPool(&.{
            .max_sets = 1,
            .pool_size_count = 1,
            .p_pool_sizes = @ptrCast(&pool_size),
        }, null);

        try device.allocateDescriptorSets(&.{
            .descriptor_pool = self.descriptor_pool,
            .descriptor_set_count = 1,
            .p_set_layouts = @ptrCast(&self.set_layout),
        }, @ptrCast(&self.descriptor_set));

        const image_info = vk.DescriptorImageInfo{
            .sampler = self.texture.sampler,
            .image_view = self.texture.view,
            .image_layout = .shader_read_only_optimal,
        };
        const write = vk.WriteDescriptorSet{
            .dst_set = self.descriptor_set,
            .dst_binding = 0,
            .dst_array_element = 0,
            .descriptor_count = 1,
            .descriptor_type = .combined_image_sampler,
            .p_image_info = @ptrCast(&image_info),
            .p_buffer_info = undefined,
            .p_texel_buffer_view = undefined,
        };
        device.updateDescriptorSets(&.{write}, &.{});

        const push_range = vk.PushConstantRange{
            .stage_flags = .{ .vertex = true, .fragment = true },
            .offset = 0,
            .size = @sizeOf(PushConstants),
        };
        self.pipeline_layout = try device.createPipelineLayout(&.{
            .set_layout_count = 1,
            .p_set_layouts = @ptrCast(&self.set_layout),
            .push_constant_range_count = 1,
            .p_push_constant_ranges = @ptrCast(&push_range),
        }, null);
    }

    pub fn destroyOnce(self: *TextRenderer) void {
        const device = self.device orelse return;
        self.destroySized();
        if (self.pipeline_layout != .null) device.destroyPipelineLayout(self.pipeline_layout, null);
        if (self.descriptor_pool != .null) device.destroyDescriptorPool(self.descriptor_pool, null);
        if (self.set_layout != .null) device.destroyDescriptorSetLayout(self.set_layout, null);
        self.texture.deinit(device);
        self.pipeline_layout = .null;
        self.descriptor_pool = .null;
        self.descriptor_set = .null;
        self.set_layout = .null;
        self.device = null;
        self.manager = null;
    }

    /// `render_pass` is the caller's pass the text is drawn in (subpass 0,
    /// one color attachment of `color_format`, no depth test).
    pub fn createSized(
        self: *TextRenderer,
        render_pass: vk.RenderPass,
        color_format: vk.Format,
        image_count: usize,
    ) !void {
        const device = self.device orelse return error.DeviceNotInitialized;
        errdefer self.destroySized();

        self.srgb_target = isSrgb(color_format);
        self.pipeline = try createPipeline(device, self.pipeline_layout, render_pass);

        self.frames = try self.allocator.alloc(InstanceBuffer, image_count);
        for (self.frames) |*f| f.* = .{};
        for (self.frames) |*f| f.* = try InstanceBuffer.create(self.manager.?, initial_capacity);
    }

    pub fn destroySized(self: *TextRenderer) void {
        const device = self.device orelse return;
        for (self.frames) |*f| f.destroy(device);
        if (self.frames.len > 0) self.allocator.free(self.frames);
        self.frames = &.{};
        if (self.pipeline != .null) {
            device.destroyPipeline(self.pipeline, null);
            self.pipeline = .null;
        }
    }

    /// Records all draws; call inside the render pass. Instance data is copied
    /// into this swap image's buffer, which the GPU is done with once the
    /// session has waited for the image's fence.
    pub fn record(self: *TextRenderer, frame: *const ash.Frame, draws: []const Draw) !void {
        const device = self.device orelse return error.DeviceNotInitialized;
        const buffer = &self.frames[frame.image_index];

        var total: usize = 0;
        for (draws) |d| total += d.instances.len;
        if (total == 0) return;
        if (total > buffer.capacity) {
            var capacity = buffer.capacity;
            while (capacity < total) capacity *= 2;
            buffer.destroy(device);
            buffer.* = try InstanceBuffer.create(self.manager.?, capacity);
        }

        var offset: usize = 0;
        for (draws) |d| {
            @memcpy(buffer.mapped[offset..][0..d.instances.len], d.instances);
            offset += d.instances.len;
        }

        const cmd = frame.cmd;
        device.cmdBindPipeline(cmd, .graphics, self.pipeline);
        device.cmdSetViewport(cmd, 0, &.{.{
            .x = 0,
            .y = 0,
            .width = @floatFromInt(frame.extent.width),
            .height = @floatFromInt(frame.extent.height),
            .min_depth = 0,
            .max_depth = 1,
        }});
        device.cmdSetScissor(cmd, 0, &.{.{ .offset = .{ .x = 0, .y = 0 }, .extent = frame.extent }});
        device.cmdBindDescriptorSets(cmd, .graphics, self.pipeline_layout, 0, &.{self.descriptor_set}, &.{});
        device.cmdBindVertexBuffers(cmd, 0, &.{buffer.buffer}, &.{0});

        const max_outline = 0.45;
        offset = 0;
        for (draws) |d| {
            defer offset += d.instances.len;
            if (d.instances.len == 0) continue;
            const outline_norm = @min(d.outline.width * self.em_size / self.px_range, max_outline);
            const push = PushConstants{
                .transform = @bitCast(d.transform),
                .outline_color = colorToFloat(d.outline.color),
                .params = .{ self.px_range, @max(outline_norm, 0), if (self.srgb_target) 1 else 0, 0 },
            };
            device.cmdPushConstants(cmd, self.pipeline_layout, .{ .vertex = true, .fragment = true }, 0, @sizeOf(PushConstants), &push);
            device.cmdDraw(cmd, 4, @intCast(d.instances.len), 0, @intCast(offset));
        }
    }
};

/// Pixels (origin top-left, y down) -> Vulkan clip space.
pub fn screenTransform(width: f32, height: f32) Mat4 {
    return .{
        .{ 2 / width, 0, 0, 0 },
        .{ 0, 2 / height, 0, 0 },
        .{ 0, 0, 1, 0 },
        .{ -1, -1, 0, 1 },
    };
}

fn colorToFloat(c: [4]u8) [4]f32 {
    return .{
        @as(f32, @floatFromInt(c[0])) / 255,
        @as(f32, @floatFromInt(c[1])) / 255,
        @as(f32, @floatFromInt(c[2])) / 255,
        @as(f32, @floatFromInt(c[3])) / 255,
    };
}

fn isSrgb(format: vk.Format) bool {
    return switch (format) {
        .r8g8b8a8_srgb, .b8g8r8a8_srgb, .a8b8g8r8_srgb_pack32, .r8g8b8_srgb, .b8g8r8_srgb => true,
        else => false,
    };
}

fn createPipeline(device: vk.DeviceProxy, layout: vk.PipelineLayout, render_pass: vk.RenderPass) !vk.Pipeline {
    const vert = try device.createShaderModule(&.{
        .code_size = vert_spv.len,
        .p_code = @ptrCast(&vert_spv),
    }, null);
    defer device.destroyShaderModule(vert, null);
    const frag = try device.createShaderModule(&.{
        .code_size = frag_spv.len,
        .p_code = @ptrCast(&frag_spv),
    }, null);
    defer device.destroyShaderModule(frag, null);

    const stages = [_]vk.PipelineShaderStageCreateInfo{
        .{ .stage = .{ .vertex = true }, .module = vert, .p_name = "main" },
        .{ .stage = .{ .fragment = true }, .module = frag, .p_name = "main" },
    };

    const binding = vk.VertexInputBindingDescription{
        .binding = 0,
        .stride = @sizeOf(GlyphInstance),
        .input_rate = .instance,
    };
    const attributes = [_]vk.VertexInputAttributeDescription{
        .{ .binding = 0, .location = 0, .format = .r32g32b32a32_sfloat, .offset = @offsetOf(GlyphInstance, "rect") },
        .{ .binding = 0, .location = 1, .format = .r32g32b32a32_sfloat, .offset = @offsetOf(GlyphInstance, "uv") },
        .{ .binding = 0, .location = 2, .format = .r8g8b8a8_unorm, .offset = @offsetOf(GlyphInstance, "color") },
    };
    const vertex_input = vk.PipelineVertexInputStateCreateInfo{
        .vertex_binding_description_count = 1,
        .p_vertex_binding_descriptions = @ptrCast(&binding),
        .vertex_attribute_description_count = attributes.len,
        .p_vertex_attribute_descriptions = &attributes,
    };
    const input_assembly = vk.PipelineInputAssemblyStateCreateInfo{
        .topology = .triangle_strip,
        .primitive_restart_enable = .false,
    };
    const viewport_state = vk.PipelineViewportStateCreateInfo{
        .viewport_count = 1,
        .p_viewports = undefined,
        .scissor_count = 1,
        .p_scissors = undefined,
    };
    const rasterization = vk.PipelineRasterizationStateCreateInfo{
        .depth_clamp_enable = .false,
        .rasterizer_discard_enable = .false,
        .polygon_mode = .fill,
        .cull_mode = .{}, // text may be seen from behind in 3D
        .front_face = .clockwise,
        .depth_bias_enable = .false,
        .depth_bias_constant_factor = 0,
        .depth_bias_clamp = 0,
        .depth_bias_slope_factor = 0,
        .line_width = 1,
    };
    const multisample = vk.PipelineMultisampleStateCreateInfo{
        .rasterization_samples = .{ .@"1" = true },
        .sample_shading_enable = .false,
        .min_sample_shading = 1,
        .alpha_to_coverage_enable = .false,
        .alpha_to_one_enable = .false,
    };
    const blend_attachment = vk.PipelineColorBlendAttachmentState{
        .blend_enable = .true,
        .src_color_blend_factor = .src_alpha,
        .dst_color_blend_factor = .one_minus_src_alpha,
        .color_blend_op = .add,
        .src_alpha_blend_factor = .one,
        .dst_alpha_blend_factor = .one_minus_src_alpha,
        .alpha_blend_op = .add,
        .color_write_mask = .{ .r = true, .g = true, .b = true, .a = true },
    };
    const color_blend = vk.PipelineColorBlendStateCreateInfo{
        .logic_op_enable = .false,
        .logic_op = .copy,
        .attachment_count = 1,
        .p_attachments = @ptrCast(&blend_attachment),
        .blend_constants = .{ 0, 0, 0, 0 },
    };
    const dynamic_states = [_]vk.DynamicState{ .viewport, .scissor };
    const dynamic_state = vk.PipelineDynamicStateCreateInfo{
        .dynamic_state_count = dynamic_states.len,
        .p_dynamic_states = &dynamic_states,
    };

    const info = vk.GraphicsPipelineCreateInfo{
        .stage_count = stages.len,
        .p_stages = &stages,
        .p_vertex_input_state = &vertex_input,
        .p_input_assembly_state = &input_assembly,
        .p_tessellation_state = null,
        .p_viewport_state = &viewport_state,
        .p_rasterization_state = &rasterization,
        .p_multisample_state = &multisample,
        .p_depth_stencil_state = null,
        .p_color_blend_state = &color_blend,
        .p_dynamic_state = &dynamic_state,
        .layout = layout,
        .render_pass = render_pass,
        .subpass = 0,
        .base_pipeline_handle = .null,
        .base_pipeline_index = -1,
    };
    var pipeline: vk.Pipeline = undefined;
    _ = try device.createGraphicsPipelines(.null, &.{info}, null, (&pipeline)[0..1]);
    return pipeline;
}
