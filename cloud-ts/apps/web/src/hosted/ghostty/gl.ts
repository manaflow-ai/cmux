// The WebGL2 calls that Ghostty's renderer imports. The other side is src/renderer/webgl/gl.zig in
// ghostty-renderer/ghostty.patch.

const FORMAT_RED = 0;
const FORMAT_SRGBA = 2;
/** Texels in one row of an array that a shader indexes. */
const TEXELS_WIDTH = 1024;

interface Attribute {
  location: number;
  size: number;
  type: number;
  offset: number;
  stride: number;
  divisor: number;
  integer: boolean;
}
interface Program {
  program: WebGLProgram;
  array: WebGLVertexArrayObject;
  attributes: Attribute[];
}
interface Texture {
  texture: WebGLTexture;
  /** Rows allocated, for an indexed array. */
  rows: number;
}

/** Texture units by sampler name. */
const UNITS: Record<string, number> = { image: 0, atlas_grayscale: 0, atlas_color: 1, bg_cells: 2 };

export function glImports(canvas: HTMLCanvasElement, memory: () => ArrayBuffer) {
  const context = canvas.getContext("webgl2", {
    alpha: false,
    antialias: false,
    depth: false,
    stencil: false,
    powerPreference: "low-power",
  });
  if (!context) return null;
  const gl = context;
  const types = [gl.UNSIGNED_BYTE, gl.BYTE, gl.UNSIGNED_SHORT, gl.SHORT, gl.UNSIGNED_INT, gl.INT, gl.FLOAT];
  const buffers = new Map<number, WebGLBuffer>();
  const textures = new Map<number, Texture>();
  const programs = new Map<number, Program>();
  let last = 0;

  const text = (pointer: number, length: number) => new TextDecoder().decode(new Uint8Array(memory(), pointer, length));
  const layout = (format: number) => (format === FORMAT_RED ? gl.RED : gl.RGBA);
  const texture = (filter: number) => {
    const made = gl.createTexture();
    if (!made) return 0;
    gl.activeTexture(gl.TEXTURE0);
    gl.bindTexture(gl.TEXTURE_2D, made);
    gl.pixelStorei(gl.UNPACK_ALIGNMENT, 1);
    gl.texParameteri(gl.TEXTURE_2D, gl.TEXTURE_MIN_FILTER, filter);
    gl.texParameteri(gl.TEXTURE_2D, gl.TEXTURE_MAG_FILTER, filter);
    gl.texParameteri(gl.TEXTURE_2D, gl.TEXTURE_WRAP_S, gl.CLAMP_TO_EDGE);
    gl.texParameteri(gl.TEXTURE_2D, gl.TEXTURE_WRAP_T, gl.CLAMP_TO_EDGE);
    textures.set(++last, { texture: made, rows: 0 });
    return last;
  };
  const shader = (type: number, source: string) => {
    const made = gl.createShader(type);
    if (!made) return null;
    gl.shaderSource(made, source);
    gl.compileShader(made);
    if (gl.getShaderParameter(made, gl.COMPILE_STATUS) || gl.isContextLost()) return made;
    console.error(gl.getShaderInfoLog(made));
    return null;
  };

  const imports = {
    bufferCreate() {
      const made = gl.createBuffer();
      if (!made) return 0;
      buffers.set(++last, made);
      return last;
    },
    bufferDelete(id: number) {
      gl.deleteBuffer(buffers.get(id) ?? null);
      buffers.delete(id);
    },
    bufferAlloc(id: number, size: number) {
      gl.bindBuffer(gl.ARRAY_BUFFER, buffers.get(id) ?? null);
      gl.bufferData(gl.ARRAY_BUFFER, size, gl.DYNAMIC_DRAW);
    },
    bufferWrite(id: number, offset: number, pointer: number, length: number) {
      gl.bindBuffer(gl.ARRAY_BUFFER, buffers.get(id) ?? null);
      gl.bufferSubData(gl.ARRAY_BUFFER, offset, new Uint8Array(memory(), pointer, length));
    },
    textureCreate(format: number, width: number, height: number, linear: number, pointer: number) {
      const id = texture(linear ? gl.LINEAR : gl.NEAREST);
      if (!id) return 0;
      const inside = format === FORMAT_RED ? gl.R8 : format === FORMAT_SRGBA ? gl.SRGB8_ALPHA8 : gl.RGBA8;
      const pixels = pointer
        ? new Uint8Array(memory(), pointer, width * height * (format === FORMAT_RED ? 1 : 4))
        : null;
      gl.texImage2D(gl.TEXTURE_2D, 0, inside, width, height, 0, layout(format), gl.UNSIGNED_BYTE, pixels);
      return id;
    },
    textureDelete(id: number) {
      gl.deleteTexture(textures.get(id)?.texture ?? null);
      textures.delete(id);
    },
    textureWrite(id: number, format: number, x: number, y: number, width: number, height: number, pointer: number) {
      gl.activeTexture(gl.TEXTURE0);
      gl.bindTexture(gl.TEXTURE_2D, textures.get(id)?.texture ?? null);
      const pixels = new Uint8Array(memory(), pointer, width * height * (format === FORMAT_RED ? 1 : 4));
      gl.texSubImage2D(gl.TEXTURE_2D, 0, x, y, width, height, layout(format), gl.UNSIGNED_BYTE, pixels);
    },
    texelsCreate: () => texture(gl.NEAREST),
    texelsWrite(id: number, pointer: number, count: number) {
      const to = textures.get(id);
      if (!to) return;
      gl.activeTexture(gl.TEXTURE0);
      gl.bindTexture(gl.TEXTURE_2D, to.texture);
      const rows = Math.max(1, Math.ceil(count / TEXELS_WIDTH));
      if (rows > to.rows) {
        to.rows = rows;
        gl.texImage2D(gl.TEXTURE_2D, 0, gl.RGBA8UI, TEXELS_WIDTH, rows, 0, gl.RGBA_INTEGER, gl.UNSIGNED_BYTE, null);
      }
      const write = (row: number, width: number, height: number) => {
        if (!width || !height) return;
        const pixels = new Uint8Array(memory(), pointer + row * TEXELS_WIDTH * 4, width * height * 4);
        gl.texSubImage2D(gl.TEXTURE_2D, 0, 0, row, width, height, gl.RGBA_INTEGER, gl.UNSIGNED_BYTE, pixels);
      };
      const full = Math.floor(count / TEXELS_WIDTH);
      write(0, TEXELS_WIDTH, full);
      write(full, count % TEXELS_WIDTH, 1);
    },
    programCreate(vertex: number, vertexLength: number, fragment: number, fragmentLength: number) {
      const program = gl.createProgram();
      const array = gl.createVertexArray();
      const above = shader(gl.VERTEX_SHADER, text(vertex, vertexLength));
      const below = shader(gl.FRAGMENT_SHADER, text(fragment, fragmentLength));
      if (!program || !array || !above || !below) return 0;
      gl.attachShader(program, above);
      gl.attachShader(program, below);
      gl.linkProgram(program);
      gl.deleteShader(above);
      gl.deleteShader(below);
      if (!gl.getProgramParameter(program, gl.LINK_STATUS)) {
        console.error(gl.getProgramInfoLog(program));
        return 0;
      }
      gl.useProgram(program);
      const block = gl.getUniformBlockIndex(program, "Globals");
      if (block !== gl.INVALID_INDEX) gl.uniformBlockBinding(program, block, 0);
      for (const [name, unit] of Object.entries(UNITS)) {
        const location = gl.getUniformLocation(program, name);
        if (location) gl.uniform1i(location, unit);
      }
      programs.set(++last, { program, array, attributes: [] });
      return last;
    },
    programDelete(id: number) {
      const found = programs.get(id);
      if (!found) return;
      gl.deleteVertexArray(found.array);
      gl.deleteProgram(found.program);
      programs.delete(id);
    },
    programAttribute(
      id: number,
      location: number,
      size: number,
      kind: number,
      offset: number,
      stride: number,
      divisor: number,
    ) {
      const type = types[kind]!;
      programs.get(id)?.attributes.push({ location, size, type, offset, stride, divisor, integer: type !== gl.FLOAT });
    },
    passBegin(red: number, green: number, blue: number, alpha: number) {
      gl.bindFramebuffer(gl.FRAMEBUFFER, null);
      gl.viewport(0, 0, gl.drawingBufferWidth, gl.drawingBufferHeight);
      gl.clearColor(red, green, blue, alpha);
      gl.clear(gl.COLOR_BUFFER_BIT);
    },
    draw(
      id: number,
      vertices: number,
      uniforms: number,
      texels: number,
      first: number,
      second: number,
      blend: number,
      primitive: number,
      vertexCount: number,
      instanceCount: number,
    ) {
      const found = programs.get(id);
      if (!found) return;
      gl.useProgram(found.program);
      gl.bindVertexArray(found.array);
      gl.bindBuffer(gl.ARRAY_BUFFER, buffers.get(vertices) ?? null);
      if (vertices)
        for (const each of found.attributes) {
          gl.enableVertexAttribArray(each.location);
          if (each.integer) gl.vertexAttribIPointer(each.location, each.size, each.type, each.stride, each.offset);
          else gl.vertexAttribPointer(each.location, each.size, each.type, false, each.stride, each.offset);
          gl.vertexAttribDivisor(each.location, each.divisor);
        }
      gl.bindBufferBase(gl.UNIFORM_BUFFER, 0, buffers.get(uniforms) ?? null);
      [first, second, texels].forEach((texel, unit) => {
        gl.activeTexture(gl.TEXTURE0 + unit);
        gl.bindTexture(gl.TEXTURE_2D, textures.get(texel)?.texture ?? null);
      });
      if (blend) {
        gl.enable(gl.BLEND);
        gl.blendFunc(gl.ONE, gl.ONE_MINUS_SRC_ALPHA);
      } else gl.disable(gl.BLEND);
      gl.drawArraysInstanced(primitive === 0 ? gl.TRIANGLES : gl.TRIANGLE_STRIP, 0, vertexCount, instanceCount);
      gl.bindVertexArray(null);
    },
  };

  return {
    imports,
    /** Give the context back now. A page may only have a few. */
    release() {
      gl.getExtension("WEBGL_lose_context")?.loseContext();
    },
  };
}
