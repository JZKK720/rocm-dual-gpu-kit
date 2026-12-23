// =============================================================================
// rocm-dual-gpu-kit
// Copyright 2026 cubecloud Limited (https://cubecloud.io)
//
// Licensed under the Apache License, Version 2.0 (the "License");
// you may not use this file except in compliance with the License.
// You may obtain a copy of the License at
//
//     http://www.apache.org/licenses/LICENSE-2.0
//
// Unless required by applicable law or agreed to in writing, software
// distributed under the License is distributed on an "AS IS" BASIS,
// WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
// See the License for the specific language governing permissions and
// limitations under the License.
// =============================================================================
// peer_vram_test.cpp
// Verify both HIP runtime peer-copy behavior and explicit host-memory staging
// on an AMD dual-GPU box (iGPU + dGPU marked non-peers).
//
// Build (via test-peer-vram.ps1):
//   clang.exe --driver-mode=g++ --hip-link --offload-arch=gfx1100 ...
// Run:
//   HIP_VISIBLE_DEVICES=0,1 peer_vram_test.exe
//
// Expected output verdict lines (grepped by the runner):
//   PEER COPY: PASS                 <- transparent host staging is accepted
//   STAGING COPY: PASS              <- dGPU -> host pinned -> iGPU works

#include <hip/hip_runtime.h>
#include <cstdio>
#include <cstdlib>
#include <cstring>

static const size_t N = 1024;          // 1 KiB of ints
static const int    PATTERN = 0xCAFEBABE;

#define HIP_CHECK(expr) do { \
    hipError_t _e = (expr); \
    if (_e != hipSuccess) { \
        fprintf(stderr, "  [hip] %s:%d %s -> %s (%d)\n", \
                __FILE__, __LINE__, #expr, hipGetErrorString(_e), (int)_e); \
    } \
} while (0)

static void print_devices() {
    int count = 0;
    HIP_CHECK(hipGetDeviceCount(&count));
    printf("  hipGetDeviceCount: %d\n", count);
    for (int d = 0; d < count; ++d) {
        hipDeviceProp_t p;
        if (hipGetDeviceProperties(&p, d) != hipSuccess) {
            printf("  device#%d: (properties unavailable)\n", d);
            continue;
        }
        printf("  device#%d  %s\n", d, p.name);
        printf("    gcnArchName:  %s\n", p.gcnArchName);
        printf("    totalGlobalMem: %llu MB\n",
               (unsigned long long)(p.totalGlobalMem / (1024 * 1024)));
        printf("    pciBusID:     %d\n", p.pciBusID);
    }
    if (count < 2) {
        printf("  [!] Need 2 devices for the peer test; got %d.\n", count);
    }
}

static bool test_peer_copy() {
    int canAccess01 = 0, canAccess10 = 0;
    hipError_t e01 = hipDeviceCanAccessPeer(&canAccess01, 0, 1);
    hipError_t e10 = hipDeviceCanAccessPeer(&canAccess10, 1, 0);
    printf("  hipDeviceCanAccessPeer(0->1): %d (err=%d)\n", canAccess01, (int)e01);
    printf("  hipDeviceCanAccessPeer(1->0): %d (err=%d)\n", canAccess10, (int)e10);

    int* d0_buf = nullptr;   // iGPU
    int* d1_buf = nullptr;   // dGPU
    int* host_fill = nullptr;
    int* verify = nullptr;
    hipError_t enableErr = hipErrorUnknown;
    hipError_t copyErr = hipErrorUnknown;
    bool peerDataOk = false;
    bool passed = false;

    if (hipSetDevice(0) != hipSuccess ||
        hipMalloc(&d0_buf, N * sizeof(int)) != hipSuccess ||
        hipSetDevice(1) != hipSuccess ||
        hipMalloc(&d1_buf, N * sizeof(int)) != hipSuccess) {
        fprintf(stderr, "  [hip] peer-copy buffer allocation failed\n");
        goto peer_done;
    }

    host_fill = (int*)malloc(N * sizeof(int));
    if (host_fill == nullptr) {
        fprintf(stderr, "  [host] peer-copy fill allocation failed\n");
        goto peer_done;
    }
    for (size_t i = 0; i < N; ++i) host_fill[i] = PATTERN;
    if (hipSetDevice(1) != hipSuccess ||
        hipMemcpy(d1_buf, host_fill, N * sizeof(int), hipMemcpyHostToDevice) != hipSuccess) {
        fprintf(stderr, "  [hip] peer-copy fill failed\n");
        goto peer_done;
    }
    free(host_fill);
    host_fill = nullptr;

    // Attempt peer access enable + peer copy.
    // On non-peers, hipDeviceEnablePeerAccess fails, but hipMemcpyPeer may use
    // transparent host-memory staging; that successful copy is a valid PASS.
    if (hipSetDevice(0) != hipSuccess) {
        fprintf(stderr, "  [hip] peer-copy device selection failed\n");
        goto peer_done;
    }
    enableErr = hipDeviceEnablePeerAccess(1, 0);
    printf("  hipDeviceEnablePeerAccess(1,0): err=%d (%s)\n",
           (int)enableErr, hipGetErrorString(enableErr));

    copyErr = hipMemcpyPeer(d0_buf, 0, d1_buf, 1, N * sizeof(int));
    printf("  hipMemcpyPeer(d0<-d1): err=%d (%s)\n",
           (int)copyErr, hipGetErrorString(copyErr));

    verify = (int*)malloc(N * sizeof(int));
    if (verify == nullptr) {
        fprintf(stderr, "  [host] peer-copy verify allocation failed\n");
        goto peer_done;
    }
    if (hipSetDevice(0) != hipSuccess ||
        hipMemcpy(verify, d0_buf, N * sizeof(int), hipMemcpyDeviceToHost) != hipSuccess) {
        fprintf(stderr, "  [hip] peer-copy verify failed\n");
        goto peer_done;
    }
    peerDataOk = true;
    for (size_t i = 0; i < N; ++i) {
        if (verify[i] != PATTERN) { peerDataOk = false; break; }
    }

    passed = copyErr == hipSuccess && peerDataOk;

peer_done:
    free(host_fill);
    free(verify);
    if (d0_buf != nullptr) HIP_CHECK(hipFree(d0_buf));
    if (d1_buf != nullptr) HIP_CHECK(hipFree(d1_buf));

    if (passed) {
        if (canAccess01 || canAccess10) {
            printf("PEER COPY: PASS (direct peer access)\n");
        } else {
            printf("PEER COPY: PASS (transparent host staging by HIP runtime)\n");
        }
    } else {
        printf("PEER COPY: FAIL (err=%d, dataOk=%d)\n", (int)copyErr, (int)peerDataOk);
    }

    return passed;
}

static bool test_staging_copy() {
    // d1_buf (dGPU) -> host pinned -> d0_buf (iGPU) -> host verify
    int* d0_buf = nullptr;
    int* d1_buf = nullptr;
    int* pinned = nullptr;
    int* verify = nullptr;
    hipError_t pinErr = hipErrorUnknown;
    bool pinnedAllocated = false;
    bool ok = false;

    if (hipSetDevice(1) != hipSuccess ||
        hipMalloc(&d1_buf, N * sizeof(int)) != hipSuccess ||
        hipSetDevice(0) != hipSuccess ||
        hipMalloc(&d0_buf, N * sizeof(int)) != hipSuccess) {
        fprintf(stderr, "  [hip] staging-copy buffer allocation failed\n");
        goto staging_done;
    }

    // hipHostMalloc gives a host-accessible pinned buffer.
    pinErr = hipHostMalloc((void**)&pinned, N * sizeof(int), hipHostMallocDefault);
    if (pinErr != hipSuccess) {
        printf("  [!] hipHostMalloc default failed (%d); retrying portable\n", (int)pinErr);
        pinned = nullptr;
        pinErr = hipHostMalloc((void**)&pinned, N * sizeof(int), hipHostMallocPortable);
    }
    if (pinErr != hipSuccess || pinned == nullptr) {
        fprintf(stderr, "  [hip] hipHostMalloc default and portable attempts failed\n");
        goto staging_done;
    }
    pinnedAllocated = true;

    // Fill d1_buf with the pattern.
    for (size_t i = 0; i < N; ++i) pinned[i] = PATTERN;
    if (hipSetDevice(1) != hipSuccess ||
        hipMemcpy(d1_buf, pinned, N * sizeof(int), hipMemcpyHostToDevice) != hipSuccess) {
        fprintf(stderr, "  [hip] staging-copy source fill failed\n");
        goto staging_done;
    }

    // Stage 1: dGPU -> host pinned.
    if (hipSetDevice(1) != hipSuccess ||
        hipMemcpy(pinned, d1_buf, N * sizeof(int), hipMemcpyDeviceToHost) != hipSuccess) {
        fprintf(stderr, "  [hip] staging-copy device-to-host failed\n");
        goto staging_done;
    }

    // Stage 2: host pinned -> iGPU.
    if (hipSetDevice(0) != hipSuccess ||
        hipMemcpy(d0_buf, pinned, N * sizeof(int), hipMemcpyHostToDevice) != hipSuccess) {
        fprintf(stderr, "  [hip] staging-copy host-to-device failed\n");
        goto staging_done;
    }

    // Verify: read d0_buf back to a fresh host buffer.
    verify = (int*)malloc(N * sizeof(int));
    if (verify == nullptr) {
        fprintf(stderr, "  [host] staging-copy verify allocation failed\n");
        goto staging_done;
    }
    if (hipSetDevice(0) != hipSuccess ||
        hipMemcpy(verify, d0_buf, N * sizeof(int), hipMemcpyDeviceToHost) != hipSuccess) {
        fprintf(stderr, "  [hip] staging-copy verify failed\n");
        goto staging_done;
    }

    ok = true;
    for (size_t i = 0; i < N; ++i) {
        if (verify[i] != PATTERN) { ok = false; break; }
    }

staging_done:
    free(verify);
    if (pinnedAllocated) HIP_CHECK(hipHostFree(pinned));
    if (d0_buf != nullptr) HIP_CHECK(hipFree(d0_buf));
    if (d1_buf != nullptr) HIP_CHECK(hipFree(d1_buf));

    if (ok) {
        printf("STAGING COPY: PASS\n");
    } else {
        printf("STAGING COPY: FAIL\n");
    }

    return ok;
}

int main() {
    printf("=== peer_vram_test ===\n");
    printf("  N=%zu ints, PATTERN=0x%X\n", N, PATTERN);
    printf("\n");
    printf("--- device enumeration ---\n");
    print_devices();

    int count = 0;
    if (hipGetDeviceCount(&count) != hipSuccess || count < 2) {
        printf("\n  [!] Skipping peer + staging tests: need 2 devices.\n");
        printf("PEER COPY: SKIP\n");
        printf("STAGING COPY: SKIP\n");
        return 2;
    }

    printf("\n--- peer copy attempt (transparent host staging may satisfy non-peers) ---\n");
    bool peerPassed = test_peer_copy();

    printf("\n--- host-memory staging workaround (expected to pass) ---\n");
    bool stagingPassed = test_staging_copy();

    printf("\n=== done ===\n");
    return peerPassed && stagingPassed ? 0 : 1;
}