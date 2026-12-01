ROCM     := $(shell ls -d /opt/rocm/core-* 2>/dev/null | sort -V | tail -1)
ifeq ($(ROCM),)
ROCM     := /opt/rocm
endif

# make predefines CXX as g++, which ?= would leave in place. Use hipcc
# where the ROCm install has it. Without it g++ will do: the program calls
# the HIP runtime but has no device code, so it only needs the platform
# define and the runtime library hipcc would have added.
ifeq ($(origin CXX),default)
CXX      := $(or $(wildcard $(ROCM)/bin/hipcc),g++)
endif
ifneq ($(notdir $(CXX)),hipcc)
HIP_CXXFLAGS := -D__HIP_PLATFORM_AMD__
HIP_LDFLAGS  := -lamdhip64
endif

CXXFLAGS ?= -O3 -I/usr/include/libdrm -I$(ROCM)/include
LDFLAGS  ?= -luring -ldrm -ldrm_amdgpu -lhsa-runtime64 -L$(ROCM)/lib -Wl,-rpath,$(ROCM)/lib

all: test_p2p_io

test_p2p_io: test_p2p_io.cpp
	$(CXX) $(CXXFLAGS) $(HIP_CXXFLAGS) $< $(LDFLAGS) $(HIP_LDFLAGS) -o $@

clean:
	rm -f test_p2p_io

.PHONY: all clean
