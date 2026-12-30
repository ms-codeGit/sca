#!/bin/bash
# Copyright (c) 2026 Huawei Technologies Co., Ltd. All rights reserved.
# This program is free software, you can redistribute it and/or modify it under the terms and conditions of
# CANN Open Software License Agreement Version 2.0 (the "License").
# Please refer to the License for details. You may not use this file except in compliance with the License.
# THIS SOFTWARE IS PROVIDED ON AN "AS IS" BASIS, WITHOUT WARRANTIES OF ANY KIND, EITHER EXPRESS OR IMPLIED,
# INCLUDING BUT NOT LIMITED TO NON-INFRINGEMENT, MERCHANTABILITY, OR FITNESS FOR A PARTICULAR PURPOSE.
# See LICENSE in the root of the software repository for the full text of the License.

set -e

########################################################################################################################
# 预定义变量
########################################################################################################################

CURRENT_DIR=$(dirname $(readlink -f ${BASH_SOURCE[0]}))
BUILD_DIR=${CURRENT_DIR}/build
OUTPUT_DIR=${CURRENT_DIR}/output
USER_ID=$(id -u)
PARENT_JOB="false"
HOST_TILING="false"
CHECK_COMPATIBLE="false"
ASAN="false"
UBSAN="false"
COV="false"
CLANG="false"
VERBOSE="false"
STRICT="false"

PR_CHANGED_FILES=""  # PR场景, 修改文件清单, 可用于标识是否PR场景

if [ "${USER_ID}" != "0" ]; then
    DEFAULT_TOOLKIT_INSTALL_DIR="${HOME}/Ascend/ascend-toolkit/latest"
    DEFAULT_INSTALL_DIR="${HOME}/Ascend/latest"
else
    DEFAULT_TOOLKIT_INSTALL_DIR="/usr/local/Ascend/ascend-toolkit/latest"
    DEFAULT_INSTALL_DIR="/usr/local/Ascend/latest"
fi

CUSTOM_OPTION="-DBUILD_OPEN_PROJECT=ON -DCMAKE_BUILD_TYPE=Release"
CUSTOM_OPTION+=" -DCMAKE_CXX_FLAGS=-w -DCMAKE_C_FLAGS=-w"

########################################################################################################################
# 预定义函数
########################################################################################################################

function help_info() {
    echo "Usage: $0 [options]"
    echo "Options:"
    echo
    echo "-h|--help            Displays help message."
    echo
    echo "-n|--op-name         Specifies the compiled operator. If there are multiple values, separate them with semicolons and use quotation marks. The default is all."
    echo "                     For example: -n \"lightning_indexer\" or -n \"lightning_indexer;sparse_flash_attention\""
    echo
    echo "-c|--compute-unit    Specifies the chip type. If there are multiple values, separate them with semicolons and use quotation marks. The default is ascend910_93."
    echo "                     Supported values: ascend910b, ascend910_93, ascend950."
    echo "                     For example: -c \"ascend910_93\" or -c \"ascend910b\""
    echo "                     The script checks whether any operator is registered for the compute unit(s) before building;"
    echo "                     compute units without registered operators are skipped (or the build is skipped entirely if none match)."
    echo
    echo "--strict             Fail the build when a compute unit has no operator registered in this repo (original behavior)."
    echo "                     By default, compute units without any registered operator are skipped and the build ends with exit 0."
    echo
    echo "--tiling_key         Sets the tiling key list for operators. If there are multiple values, separate them with semicolons and use quotation marks. The default is all."
    echo "                     For example: --tiling_key \"1\" or --tiling_key \"1;2;3;4\""
    echo
    echo "--verbose            Displays more compilation information."
    echo
}

function log() {
    local current_time=`date +"%Y-%m-%d %H:%M:%S"`
    echo "[$current_time] "$1
}

function set_env()
{
    source $ASCEND_CANN_PACKAGE_PATH/bin/setenv.bash || echo "0"

    export BISHENG_REAL_PATH=$(which bisheng || true)

    if [ -z "${BISHENG_REAL_PATH}" ];then
        log "Error: bisheng compilation tool not found, Please check whether the cann package or environment variables are set."
        exit 1
    fi
}

function clean()
{
    if [ -n "${BUILD_DIR}" ];then
        rm -rf ${BUILD_DIR}
    fi

    mkdir -p ${BUILD_DIR} ${OUTPUT_DIR}
}

function cmake_config()
{
    local extra_option="$1"
    log "Info: cmake config ${CUSTOM_OPTION} ${extra_option} ."
    cmake ..  ${CUSTOM_OPTION} ${extra_option}
}

function build()
{
    local target="$1"
    if [ "${VERBOSE}" == "true" ];then
        local option="--verbose"
    fi
    cmake --build . --target ${target} ${JOB_NUM} ${option}
}

build_lib() {
  echo $dotted_line
  echo "Start to build libs ${BUILD_LIBS[@]}"
  clean

  cd "${BUILD_DIR}" && cmake .. ${CUSTOM_OPTION} -DENABLE_BUILT_IN=ON

  for lib in "${BUILD_LIBS[@]}"; do
    echo "Building target ${lib}"
    cmake --build . --target ${lib} ${JOB_NUM}
  done

  echo $dotted_line
  echo "Build libs ${BUILD_LIBS[@]} success"
  echo $dotted_line
}

function gen_bisheng(){
    local ccache_program=$1
    local gen_bisheng_dir=${BUILD_DIR}/gen_bisheng_dir

    if [ ! -d "${gen_bisheng_dir}" ];then
        mkdir -p ${gen_bisheng_dir}
    fi

    pushd ${gen_bisheng_dir}
    $(> bisheng)
    echo "#!/bin/bash" >> bisheng
    echo "ccache_args=""\"""${ccache_program} ${BISHENG_REAL_PATH}""\"" >> bisheng
    echo "args=""$""@" >> bisheng

    if [ "${VERBOSE}" == "true" ];then
        echo "echo ""\"""$""{ccache_args} ""$""args""\"" >> bisheng
    fi

    echo "eval ""\"""$""{ccache_args} ""$""args""\"" >> bisheng
    chmod +x bisheng

    export PATH=${gen_bisheng_dir}:$PATH
    popd
}

# 检查代码仓中是否有算子注册到指定的芯片类型(compute unit)
# 算子通过 src/<op_name>/op_host/*_def.cpp 中的 AICore().AddConfig("<compute_unit>") 注册芯片类型
# 用法: check_op_registration "<compute_unit>"
# 返回: 0=有算子注册; 1=无算子注册
function check_op_registration()
{
    local compute_unit="$1"
    local op_src_dir=${CURRENT_DIR}/src
    local registered_op=""

    if [ ! -d "${op_src_dir}" ];then
        log "Warning: operator source directory not found: ${op_src_dir}"
        return 1
    fi

    # 遍历 src 下所有 op_host/*_def.cpp, 查找 AddConfig("<compute_unit>") 注册
    # 兼容两种注册形式: AddConfig("ascend910b") 与 AddConfig("ascend910b", config)
    local old_ifs=${IFS}
    IFS=$' \t\n'
    for def_file in $(find ${op_src_dir} -type f -name "*_def.cpp" 2>/dev/null); do
        if grep -qE "AddConfig\([\"']${compute_unit}[\"']([,)]|\")" ${def_file};then
            registered_op=$(basename $(dirname $(dirname ${def_file})))
            break
        fi
    done
    IFS=${old_ifs}

    if [ -n "${registered_op}" ];then
        log "Info: found operator '${registered_op}' registered for compute unit '${compute_unit}'."
        return 0
    fi

    return 1
}

# 编译前检查: 逐个检查 -c 指定的芯片类型是否在代码仓中有算子注册
# -c 支持分号分隔的多芯片, 只保留有算子注册的芯片继续编译;
# 若所有指定芯片均无算子注册, 则跳过编译并正常退出(exit 0); --strict 模式下报错退出(exit 1)
function check_compute_unit_registration()
{
    local input_units="${ascend_compute_unit}"
    local valid_units=""
    local unit=""
    local skipped_units=""

    # 未指定 -c 时不做检查, 保持原有行为(默认 ascend910_93 由 CMakeLists.txt 定义)
    if [ -z "${input_units}" ];then
        return 0
    fi

    local old_ifs=${IFS}
    IFS=";"
    for unit in ${input_units};do
        unit=$(echo "${unit}" | sed 's/^[[:space:]]*//;s/[[:space:]]*$//')
        if [ -z "${unit}" ];then
            continue
        fi
        if check_op_registration "${unit}";then
            valid_units="${valid_units}${unit};"
        else
            skipped_units="${skipped_units}${unit} "
        fi
    done
    # 恢复 IFS 前先拼接结果, 避免影响后续命令分词
    IFS=${old_ifs}

    if [ -n "${skipped_units}" ];then
        log "Warning: no operator registered in this repo for compute unit(s): ${skipped_units}"
    fi

    if [ -z "${valid_units}" ];then
        if [ "${STRICT}" == "true" ];then
            log "Error: no operator registered in this repo for compute unit(s): ${skipped_units}, build aborted (--strict mode)."
            exit 1
        fi
        log "Info: none of the specified compute unit(s) [${input_units}] has any operator registered in this repo, skip build and exit normally."
        exit 0
    fi

    # 去掉末尾分号, 更新 -c 传入的芯片列表为有算子注册的子集
    valid_units=${valid_units%;*}
    ascend_compute_unit="${valid_units}"
    CUSTOM_OPTION="${CUSTOM_OPTION} -DASCEND_COMPUTE_UNIT=${valid_units}"
    if [ "${valid_units}" != "${input_units}" ];then
        log "Info: compute unit(s) with registered operators: ${valid_units} (input: ${input_units})"
    fi
}

function build_package(){
    build package
}

function build_host(){
    build_package
}

function build_kernel(){
    build ops_kernel
}

########################################################################################################################
# 参数解析处理
########################################################################################################################

while [[ $# -gt 0 ]]; do
    case $1 in
    -h|--help)
        help_info
        exit
        ;;
    -n|--op-name)
        ascend_op_name="$2"
        shift 2
        ;;
    -c|--compute-unit)
        ascend_compute_unit="$2"
        shift 2
        ;;
    --ccache)
        CCACHE_PROGRAM="$2"
        shift 2
        ;;
    -p|--package-path)
        ascend_package_path="$2"
        shift 2
        ;;
    -b|--build)
        BUILD="$2"
        shift 2
        ;;
    -f|--changed_list)
        PR_CHANGED_FILES="$2"
        shift 2
        ;;
    --parent_job)
        PARENT_JOB="true"
        shift
        ;;
    --enable_host_tiling)
        HOST_TILING="true"
        shift
        ;;
    --disable-check-compatible|--disable-check-compatiable)
        CHECK_COMPATIBLE="false"
        shift
        ;;
    --op_build_tool)
        op_build_tool="$2"
        shift 2
        ;;
    --ascend_cmake_dir)
        ascend_cmake_dir="$2"
        shift 2
        ;;
    --verbose)
        VERBOSE="true"
        shift
        ;;
    --clang)
        CLANG="true"
        shift
        ;;
    --strict)
        STRICT="true"
        shift
        ;;
    --tiling-key|--tiling_key)
        TILING_KEY="$2"
        shift 2
        ;;
    --op_debug_config)
        OP_DEBUG_CONFIG="$2"
        shift 2
        ;;
    --opapi)
        BUILD_LIBS+=("opapi_transformer")
        ENABLE_CREATE_LIB=TRUE
        shift
        ;;
    --ophost)
        BUILD_LIBS+=("ophost_transformer")
        ENABLE_CREATE_LIB=TRUE
        shift
        ;;
    --ops-compile-options)
        OPS_COMPILE_OPTIONS="$2"
        shift 2
        ;;
    *)
        help_info
        exit 1
        ;;
    esac
done

# 编译前检查: 检查 -c 指定的芯片类型在代码仓中是否有算子注册
# - 无注册的芯片会被剔除; 全部无注册时跳过编译正常退出; 该函数内部会将
#   -DASCEND_COMPUTE_UNIT 追加到 CUSTOM_OPTION (仅追加有效芯片)
check_compute_unit_registration

if [ -n "${ascend_op_name}" ];then
    CUSTOM_OPTION="${CUSTOM_OPTION} -DASCEND_OP_NAME=${ascend_op_name}"
fi

if [ -n "${op_build_tool}" ];then
    CUSTOM_OPTION="${CUSTOM_OPTION} -DOP_BUILD_TOOL=${op_build_tool}"
fi

if [ -n "${ascend_cmake_dir}" ];then
    CUSTOM_OPTION="${CUSTOM_OPTION} -DASCEND_CMAKE_DIR=${ascend_cmake_dir}"
fi

if [ -n "${TILING_KEY}" ];then
    CUSTOM_OPTION="${CUSTOM_OPTION} -DTILING_KEY=${TILING_KEY}"
fi

if [ -n "${OP_DEBUG_CONFIG}" ];then
    CUSTOM_OPTION="${CUSTOM_OPTION} -DOP_DEBUG_CONFIG=${OP_DEBUG_CONFIG}"
fi

if [ -n "${OPS_COMPILE_OPTIONS}" ];then
    CUSTOM_OPTION="${CUSTOM_OPTION} -DOPS_COMPILE_OPTIONS=${OPS_COMPILE_OPTIONS}"
fi

if [ "${HOST_TILING}" == "true" ];then
    CUSTOM_OPTION="${CUSTOM_OPTION} -DENABLE_HOST_TILING=true"
fi

if [ -n "${ascend_package_path}" ];then
    ASCEND_CANN_PACKAGE_PATH=${ascend_package_path}
elif [ -n "${ASCEND_HOME_PATH}" ];then
    ASCEND_CANN_PACKAGE_PATH=${ASCEND_HOME_PATH}
elif [ -n "${ASCEND_OPP_PATH}" ];then
    ASCEND_CANN_PACKAGE_PATH=$(dirname ${ASCEND_OPP_PATH})
elif [ -d "${DEFAULT_TOOLKIT_INSTALL_DIR}" ];then
    ASCEND_CANN_PACKAGE_PATH=${DEFAULT_TOOLKIT_INSTALL_DIR}
elif [ -d "${DEFAULT_INSTALL_DIR}" ];then
    ASCEND_CANN_PACKAGE_PATH=${DEFAULT_INSTALL_DIR}
else
    log "Error: Please set the toolkit package installation directory through parameter -p|--package-path."
    exit 1
fi

if [ "${PARENT_JOB}" == "false" ]; then
    CPU_NUM=$(($(cat /proc/cpuinfo | grep "^processor" | wc -l)*2))
    if [ -n "${OPS_CPU_NUMBER}" ]; then
        if [[ "${OPS_CPU_NUMBER}" =~ ^[0-9]+$ ]]; then
            CPU_NUM="${OPS_CPU_NUMBER}"
        fi
    fi
    JOB_NUM="-j${CPU_NUM}"
fi

CUSTOM_OPTION="${CUSTOM_OPTION} -DCUSTOM_ASCEND_CANN_PACKAGE_PATH=${ASCEND_CANN_PACKAGE_PATH} -DCHECK_COMPATIBLE=${CHECK_COMPATIBLE}"

########################################################################################################################
# 处理流程
########################################################################################################################

set_env

clean

if [ -n "${CCACHE_PROGRAM}" ]; then
    if [ "${CCACHE_PROGRAM}" == "false" ] || [ "${CCACHE_PROGRAM}" == "off" ]; then
        CUSTOM_OPTION="${CUSTOM_OPTION} -DENABLE_CCACHE=OFF"
    elif [ -f "${CCACHE_PROGRAM}" ];then
        CUSTOM_OPTION="${CUSTOM_OPTION} -DENABLE_CCACHE=ON -DCUSTOM_CCACHE=${CCACHE_PROGRAM}"
        gen_bisheng ${CCACHE_PROGRAM}
    fi
else
    # 判断有无默认的ccache 如果有则使用
    ccache_system=$(which ccache || true)
    if [ -n "${ccache_system}" ];then
        CUSTOM_OPTION="${CUSTOM_OPTION} -DENABLE_CCACHE=ON -DCUSTOM_CCACHE=${ccache_system}"
        gen_bisheng ${ccache_system}
    fi
fi

cd ${BUILD_DIR}
if [[ "$ENABLE_CREATE_LIB" == "TRUE" ]]; then
    build_lib
elif [ "${BUILD}" == "host" ];then
    cmake_config -DENABLE_OPS_KERNEL=OFF
    build_host
    # TO DO
    rm -rf ${CURRENT_DIR}/output
    mkdir -p ${CURRENT_DIR}/output
    cp ${BUILD_DIR}/*.run ${CURRENT_DIR}/output
elif [ "${BUILD}" == "kernel" ];then
    cmake_config -DENABLE_OPS_HOST=OFF
    build_kernel
elif [ -n "${BUILD}" ];then
    cmake_config
    build ${BUILD}
else
    cmake_config
    build_package
fi
