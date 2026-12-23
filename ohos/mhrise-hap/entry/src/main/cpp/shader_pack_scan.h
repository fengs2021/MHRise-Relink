#pragma once
// Launcher-stage shader pack builder for OHOS: scans the game's own PAK files for NVN SDF
// programs and writes <data>/rise_shaders.pack (RSPK), the same format the runtime's
// shader_warmup module reads to translate ahead of time. Portable of Android's
// GameShaderPackBuilder.buildResumable + ShaderPackBuildDialog.

#include <string>

namespace shaderpack {

// Starts scanning in a background thread. Returns "" when the worker started (or is
// already running), else a short error text. game_root: folder holding romfs/ and aoc/.
std::string start(const std::string& game_root, const std::string& data_dir);

// JSON: {"running":bool,"phase":"idle|index|scan|commit|done|failed|cancelled",
//        "percent":int(-1 while indexing),"rows":N,"total":N,"shaders":N,
//        "computes":N,"skipped":N,"bytes":N,"error":"..."}
std::string status();

// Asks the running scan to stop; the partial .building file stays resumable.
void cancel();

// Drops the staging pack and its checkpoint so the next start rescans from row 0.
void clear(const std::string& data_dir);

// Validates <data>/rise_shaders.pack in full. JSON:
// {"valid":bool,"shaders":N,"computes":N,"warm":N,"bytes":N,"error":"..."}
std::string info(const std::string& data_dir);

}  // namespace shaderpack
