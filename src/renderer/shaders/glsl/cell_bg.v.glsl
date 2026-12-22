#include "common.glsl"

layout(binding = 1, std430) readonly buffer bg_cells {
    uint cells[];
};

// Each instance is a row, drawn as a quad which spans its first through
// last cell with a background. The fragment shader picks the cell colors.
void main() {
    uint vid = uint(gl_VertexID);
    uvec2 grid_size = unpack2u16(grid_size_packed_2u16);
    uint row = uint(gl_InstanceID);

    uint start = row * grid_size.x;
    uint left = 0u;
    while (left < grid_size.x && unpack4u8(cells[start + left]).a == 0u) left += 1u;

    // Rows without backgrounds leave the layers below untouched.
    if (left == grid_size.x) {
        gl_Position = vec4(2.0, 2.0, 0.0, 1.0);
        return;
    }

    uvec2 edge = uvec2(left, row + (vid >> 1u));
    if ((vid & 1u) != 0u) {
        edge.x = grid_size.x;
        while (unpack4u8(cells[start + edge.x - 1u]).a == 0u) edge.x -= 1u;
    }

    // Edges may extend in to the padding on sides.
    vec2 pos = grid_padding.wx + cell_size * vec2(edge);
    if (edge.x == 0u && (padding_extend & EXTEND_LEFT) != 0u) pos.x = 0.0;
    if (edge.x == grid_size.x && (padding_extend & EXTEND_RIGHT) != 0u) pos.x = screen_size.x;
    if (edge.y == 0u && (padding_extend & EXTEND_UP) != 0u) pos.y = 0.0;
    if (edge.y == grid_size.y && (padding_extend & EXTEND_DOWN) != 0u) pos.y = screen_size.y;

    // Snap to whole pixels so that rows share edges exactly. A pixel center
    // on an edge belongs to the cell on its right or below.
    pos = clamp(ceil(pos - 0.5), vec2(0.0), screen_size);
    vec2 clip = (pos / screen_size) * 2.0 - 1.0;
    gl_Position = vec4(clip.x, -clip.y, 0.0, 1.0);
}
