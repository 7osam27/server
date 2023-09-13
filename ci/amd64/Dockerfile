
ARG TRITON_VERSION 
ARG TRITON_CONTAINER_VERSION
ARG BASE_IMAGE

FROM ${BASE_IMAGE} as buildbase

ARG TRITON_VERSION
ARG TRITON_CONTAINER_VERSION

# Ensure apt-get won't prompt for selecting options
ENV DEBIAN_FRONTEND=noninteractive

# Install docker and cmake sourcelist and key
RUN apt-get update -qq \
      && apt-get install -qq -y \
            ca-certificates curl gnupg gpg wget \
      && install -m 0755 -d /etc/apt/keyrings \
      # Docker
      && curl -fsSL https://download.docker.com/linux/ubuntu/gpg | gpg --dearmor -o /etc/apt/keyrings/docker.gpg \
      && chmod a+r /etc/apt/keyrings/docker.gpg \
      && . /etc/os-release \
      && echo "deb [arch="$(dpkg --print-architecture)" signed-by=/etc/apt/keyrings/docker.gpg] https://download.docker.com/linux/ubuntu $VERSION_CODENAME stable" \
      | tee /etc/apt/sources.list.d/docker.list > /dev/null \
      # CMake
      && wget -O - https://apt.kitware.com/keys/kitware-archive-latest.asc 2>/dev/null \
      | gpg --dearmor - \
      | tee /etc/apt/keyrings/kitware-archive-keyring.gpg >/dev/null \
      && echo "deb [signed-by=/etc/apt/keyrings/kitware-archive-keyring.gpg] https://apt.kitware.com/ubuntu/ $UBUNTU_CODENAME main" \
      | tee /etc/apt/sources.list.d/kitware.list >/dev/null 

# libcurl4-openSSL-dev is needed for GCS
# python3-dev is needed by Torchvision
# python3-pip and libarchive-dev is needed by python backend
# libxml2-dev is needed for Azure Storage
# scons is needed for armnn_tflite backend build dep
RUN apt-get update -qq \
      && apt-get install -qq -y --no-install-recommends \
          ca-certificates \
          autoconf \
          automake \
          build-essential \
          cmake \
          cmake-data \
          git \
          gperf \
          libre2-dev \
          libssl-dev \
          libtool \
          libcurl4-openssl-dev \
          libb64-dev \
          libgoogle-perftools-dev \
          patchelf \
          python3-dev \
          python3-pip \
          python3-setuptools \
          rapidjson-dev \
          scons \
          software-properties-common \
          pkg-config \
          unzip \
          wget \
          zlib1g-dev \
          libarchive-dev \
          libxml2-dev \
          libnuma-dev \
      && rm -rf /var/lib/apt/lists/*

RUN pip3 install --upgrade pip \
      && pip3 install --upgrade wheel setuptools docker



# Install boost version >= 1.78 for boost::span
# Current libboost-dev apt packages are < 1.78, so install from tar.gz

RUN curl -SL https://boostorg.jfrog.io/artifactory/main/release/1.80.0/source/boost_1_80_0.tar.gz -o /tmp/boost.tar.gz \
      && (cd /tmp && tar xzf boost.tar.gz) \
      && mv /tmp/boost_1_80_0/boost /usr/include/boost

ENV TRITON_SERVER_VERSION ${TRITON_VERSION}
ENV NVIDIA_TRITON_SERVER_VERSION ${TRITON_CONTAINER_VERSION}

WORKDIR /workspace
RUN rm -fr *
COPY . .
ENTRYPOINT []

WORKDIR /opt/
RUN wget "https://repo.anaconda.com/miniconda/Miniconda3-py310_23.1.0-1-Linux-x86_64.sh" -O miniconda.sh -q \
      && echo "32d73e1bc33fda089d7cd9ef4c1be542616bd8e437d1f77afeeaf7afdb019787" "miniconda.sh" > shasum \
      && sha256sum -c ./shasum \
      && sh miniconda.sh -b -p /opt/conda \
      && rm miniconda.sh shasum \
      && find /opt/conda/ -follow -type f -name '*.a' -delete \
      && find /opt/conda/ -follow -type f -name '*.js.map' -delete \
      && /opt/conda/bin/conda clean -afy
ENV PATH /opt/conda/bin:${PATH}

ARG BUILDBASE_IMAGE=buildbase
FROM ${BUILDBASE_IMAGE} as build

ARG TRITON_VERSION
ARG CMAKE_BUILD_TYPE=Release
ARG CMAKE_INSTALL_PREFIX=/tmp/tritonbuild/tritonserver/install
ARG CMAKE_BUILD_DIR=/tmp/tritonbuild/tritonserver/build
ARG TRITON_COMMON_REPO_TAG=main
ARG TRITON_CORE_REPO_TAG=main
ARG TRITON_BACKEND_REPO_TAG=main
ARG TRITON_THIRD_PARTY_REPO_TAG=main
ARG TRITON_ENABLE_LOGGING=OFF
ARG ARG TRITON_ENABLE_STATS=OFF
ARG ARG TRITON_ENABLE_METRICS=OFF
ARG ARG TRITON_ENABLE_METRICS_GPU=OFF
ARG ARG TRITON_ENABLE_METRICS_CPU=OFF
ARG ARG TRITON_ENABLE_TRACING=OFF
ARG ARG TRITON_ENABLE_NVTX=OFF
ARG ARG TRITON_ENABLE_GPU=OFF
ARG ARG TRITON_MIN_COMPUTE_CAPABILITY=6.0
ARG ARG TRITON_ENABLE_MALI_GPU=OFF
ARG ARG TRITON_ENABLE_GRPC=OFF
ARG ARG TRITON_ENABLE_HTTP=OFF
ARG ARG TRITON_ENABLE_SAGEMAKER=OFF
ARG ARG TRITON_ENABLE_VERTEX_AI=OFF
ARG ARG TRITON_ENABLE_GCS=OFF
ARG ARG TRITON_ENABLE_S3=OFF
ARG ARG TRITON_ENABLE_AZURE_STORAGE=OFF
ARG ARG TRITON_ENABLE_ENSEMBLE=OFF
ARG TRITON_ENABLE_TENSORRT=OFF

WORKDIR /workspace
RUN mkdir -p /tmp/tritonbuild/tritonserver/build \
      && cd /tmp/tritonbuild/tritonserver/build \
      && cmake \
            -DTRT_VERSION=${TRT_VERSION} \
            -DCMAKE_TOOLCHAIN_FILE=${CMAKE_TOOLCHAIN_FILE} \
            -DVCPKG_TARGET_TRIPLET=${VCPKG_TARGET_TRIPLET} \
            -DCMAKE_BUILD_TYPE=${CMAKE_BUILD_TYPE} \
            -DCMAKE_INSTALL_PREFIX:PATH=${CMAKE_INSTALL_PREFIX} \
            -DTRITON_VERSION:STRING=$(cat TRITON_VERSION) \
            -DTRITON_COMMON_REPO_TAG:STRING=${TRITON_COMMON_REPO_TAG} \
            -DTRITON_CORE_REPO_TAG:STRING=${TRITON_CORE_REPO_TAG} \
            -DTRITON_BACKEND_REPO_TAG:STRING=${TRITON_BACKEND_REPO_TAG} \
            -DTRITON_THIRD_PARTY_REPO_TAG:STRING=${TRITON_THIRD_PARTY_REPO_TAG} \
            -DTRITON_ENABLE_LOGGING:BOOL=${TRITON_ENABLE_LOGGING} \
            -DTRITON_ENABLE_STATS:BOOL=${TRITON_ENABLE_STATS} \
            -DTRITON_ENABLE_METRICS:BOOL=${TRITON_ENABLE_METRICS} \
            -DTRITON_ENABLE_METRICS_GPU:BOOL=${TRITON_ENABLE_METRICS_GPU} \
            -DTRITON_ENABLE_METRICS_CPU:BOOL=${TRITON_ENABLE_METRICS_CPU} \
            -DTRITON_ENABLE_TRACING:BOOL=${TRITON_ENABLE_TRACING} \
            -DTRITON_ENABLE_NVTX:BOOL=${TRITON_ENABLE_NVTX} \
            -DTRITON_ENABLE_GPU:BOOL=${TRITON_ENABLE_GPU} \
            -DTRITON_MIN_COMPUTE_CAPABILITY=${TRITON_MIN_COMPUTE_CAPABILITY} \
            -DTRITON_ENABLE_MALI_GPU:BOOL=${TRITON_ENABLE_MALI_GPU} \
            -DTRITON_ENABLE_GRPC:BOOL=${TRITON_ENABLE_GRPC} \
            -DTRITON_ENABLE_HTTP:BOOL=${TRITON_ENABLE_HTTP} \
            -DTRITON_ENABLE_SAGEMAKER:BOOL=${TRITON_ENABLE_SAGEMAKER} \
            -DTRITON_ENABLE_VERTEX_AI:BOOL=${TRITON_ENABLE_VERTEX_AI} \
            -DTRITON_ENABLE_GCS:BOOL=${TRITON_ENABLE_GCS} \
            -DTRITON_ENABLE_S3:BOOL=${TRITON_ENABLE_S3} \
            -DTRITON_ENABLE_AZURE_STORAGE:BOOL=${TRITON_ENABLE_AZURE_STORAGE} \
            -DTRITON_ENABLE_ENSEMBLE:BOOL=${TRITON_ENABLE_ENSEMBLE} \
            -DTRITON_ENABLE_TENSORRT:BOOL=${TRITON_ENABLE_TENSORRT} \
            -S /workspace \
            -B ${CMAKE_BUILD_DIR} \
      && make -j24 VERBOSE=0 install
