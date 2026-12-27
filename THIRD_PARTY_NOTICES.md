# 第三方组件

MIT 授权覆盖本项目原创内容。第三方商标归各自权利人所有。项目与所支持产品的厂商没有官方隶属关系。

- 网络组件及其依赖版本见 [go.mod](Mobile/Network/go.mod) 和 [go.sum](Mobile/Network/go.sum)。下方保留 Tailscale 的许可原文。
- 本地语音构建脚本另行获取 [transcribe.cpp](https://github.com/handy-computer/transcribe.cpp/tree/v0.6.0)。用户可另行下载 [Cohere 语音模型](https://huggingface.co/handy-computer/cohere-transcribe-2.0-nano-gguf)。本源码仓库不包含这些二进制或权重。
- 分发编译产物前请按目标平台核对实际链接的 Go 模块、语音引擎及其依赖的许可证和声明。模型权重需另行核对使用和再分发条件。

## Tailscale
BSD 3-Clause License

Copyright (c) 2020 Tailscale Inc & contributors.

Redistribution and use in source and binary forms, with or without
modification, are permitted provided that the following conditions are met:

1. Redistributions of source code must retain the above copyright notice, this
   list of conditions and the following disclaimer.

2. Redistributions in binary form must reproduce the above copyright notice,
   this list of conditions and the following disclaimer in the documentation
   and/or other materials provided with the distribution.

3. Neither the name of the copyright holder nor the names of its
   contributors may be used to endorse or promote products derived from
   this software without specific prior written permission.

THIS SOFTWARE IS PROVIDED BY THE COPYRIGHT HOLDERS AND CONTRIBUTORS "AS IS"
AND ANY EXPRESS OR IMPLIED WARRANTIES, INCLUDING, BUT NOT LIMITED TO, THE
IMPLIED WARRANTIES OF MERCHANTABILITY AND FITNESS FOR A PARTICULAR PURPOSE ARE
DISCLAIMED. IN NO EVENT SHALL THE COPYRIGHT HOLDER OR CONTRIBUTORS BE LIABLE
FOR ANY DIRECT, INDIRECT, INCIDENTAL, SPECIAL, EXEMPLARY, OR CONSEQUENTIAL
DAMAGES (INCLUDING, BUT NOT LIMITED TO, PROCUREMENT OF SUBSTITUTE GOODS OR
SERVICES; LOSS OF USE, DATA, OR PROFITS; OR BUSINESS INTERRUPTION) HOWEVER
CAUSED AND ON ANY THEORY OF LIABILITY, WHETHER IN CONTRACT, STRICT LIABILITY,
OR TORT (INCLUDING NEGLIGENCE OR OTHERWISE) ARISING IN ANY WAY OUT OF THE USE
OF THIS SOFTWARE, EVEN IF ADVISED OF THE POSSIBILITY OF SUCH DAMAGE.
