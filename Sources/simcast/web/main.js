'use strict';

// Page elements shared by the other scripts, loaded first.

const canvas = document.getElementById('view');
const statusEl = document.getElementById('status');
const enterBtn = document.getElementById('enter');
const gl = canvas.getContext('webgl2', { alpha: true, antialias: true, xrCompatible: true });
