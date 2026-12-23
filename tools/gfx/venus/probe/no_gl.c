/* SPDX-License-Identifier: GPL-2.0-or-later */
// virglrenderer links libepoxy, and libepoxy asks ANGLE. The probe never starts OpenGL, so no ANGLE is inside.
void *eglGetProcAddress(const char *name) { return (void)name, (void *)0; }
