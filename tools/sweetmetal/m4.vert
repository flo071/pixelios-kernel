#version 450
/* Stage-M4 gate: a triangle from gl_VertexIndex, colors per corner (docs/research/46). */
layout(location = 0) out vec3 v_color;

void main()
{
	vec2 p[3] = vec2[](vec2(-0.8, -0.8), vec2(0.8, -0.8), vec2(0.0, 0.8));
	vec3 c[3] = vec3[](vec3(1.0, 0.0, 0.0), vec3(0.0, 1.0, 0.0), vec3(0.0, 0.0, 1.0));

	gl_Position = vec4(p[gl_VertexIndex], 0.0, 1.0);
	v_color = c[gl_VertexIndex];
}
