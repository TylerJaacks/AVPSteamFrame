'use strict';

// WebGL: one shader that draws either the video picture or a solid dot, the
// meshes it is drawn on, and the texture the decoded video is uploaded to.

function shader(type, src) {
  const s = gl.createShader(type);
  gl.shaderSource(s, src);
  gl.compileShader(s);
  if (!gl.getShaderParameter(s, gl.COMPILE_STATUS)) throw new Error(gl.getShaderInfoLog(s));
  return s;
}

const program = gl.createProgram();
gl.attachShader(program, shader(gl.VERTEX_SHADER, `#version 300 es
in vec3 p; in vec2 uv; uniform mat4 m; uniform vec2 ux; out vec2 v;
void main() { v = vec2(uv.x * ux.x + ux.y, uv.y); gl_Position = m * vec4(p, 1.0); }`));
gl.attachShader(program, shader(gl.FRAGMENT_SHADER, `#version 300 es
precision mediump float;
in vec2 v; uniform sampler2D t; uniform vec4 c; out vec4 o;
void main() {
  if (c.a > 0.0) { if (distance(v, vec2(0.5)) > 0.5) discard; o = c; }
  else o = vec4(texture(t, v).rgb, 1.0);
}`));
gl.bindAttribLocation(program, 0, 'p');
gl.bindAttribLocation(program, 1, 'uv');
gl.linkProgram(program);
const uM = gl.getUniformLocation(program, 'm');
const uC = gl.getUniformLocation(program, 'c');
const uX = gl.getUniformLocation(program, 'ux');
const WHOLE = [1, 0], LEFT_HALF = [0.5, 0], RIGHT_HALF = [0.5, 0.5];

function mesh(data) {
  const vao = gl.createVertexArray();
  gl.bindVertexArray(vao);
  gl.bindBuffer(gl.ARRAY_BUFFER, gl.createBuffer());
  gl.bufferData(gl.ARRAY_BUFFER, new Float32Array(data), gl.STATIC_DRAW);
  gl.enableVertexAttribArray(0);
  gl.vertexAttribPointer(0, 3, gl.FLOAT, false, 20, 0);
  gl.enableVertexAttribArray(1);
  gl.vertexAttribPointer(1, 2, gl.FLOAT, false, 20, 12);
  gl.bindVertexArray(null);
  return { vao, count: data.length / 5 };
}

// Unit quad as a triangle strip; uv (0,0) is the top-left of the picture.
const quad = mesh([-1, -1, 0, 0, 1, 1, -1, 0, 1, 1, -1, 1, 0, 0, 0, 1, 1, 0, 1, 0]);

const texture = gl.createTexture();
gl.bindTexture(gl.TEXTURE_2D, texture);
gl.texImage2D(gl.TEXTURE_2D, 0, gl.RGBA, 1, 1, 0, gl.RGBA, gl.UNSIGNED_BYTE, new Uint8Array([24, 26, 32, 255]));
gl.texParameteri(gl.TEXTURE_2D, gl.TEXTURE_MIN_FILTER, gl.LINEAR);
gl.texParameteri(gl.TEXTURE_2D, gl.TEXTURE_MAG_FILTER, gl.LINEAR);
gl.texParameteri(gl.TEXTURE_2D, gl.TEXTURE_WRAP_S, gl.CLAMP_TO_EDGE);
gl.texParameteri(gl.TEXTURE_2D, gl.TEXTURE_WRAP_T, gl.CLAMP_TO_EDGE);

function uploadFrame() {
  if (!dirty || !latest) return;
  dirty = false;
  gl.bindTexture(gl.TEXTURE_2D, texture);
  gl.texImage2D(gl.TEXTURE_2D, 0, gl.RGBA, gl.RGBA, gl.UNSIGNED_BYTE, latest);
}

function mul(a, b) {
  const o = new Float32Array(16);
  for (let c = 0; c < 4; c++) {
    for (let r = 0; r < 4; r++) {
      o[c * 4 + r] = a[r] * b[c * 4] + a[4 + r] * b[c * 4 + 1] + a[8 + r] * b[c * 4 + 2] + a[12 + r] * b[c * 4 + 3];
    }
  }
  return o;
}

function draw(m, matrix, color, crop) {
  gl.uniformMatrix4fv(uM, false, matrix);
  gl.uniform2fv(uX, crop || WHOLE);
  gl.uniform4fv(uC, color || [0, 0, 0, 0]);
  gl.bindVertexArray(m.vao);
  gl.drawArrays(gl.TRIANGLE_STRIP, 0, m.count);
}
