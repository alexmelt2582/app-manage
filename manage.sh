#!/bin/bash
###############################################################################
# 脚本名称：manager.sh
# 描述：应用管理总控脚本（支持升级、校验、回滚三大模式）
###############################################################################

# ==========================================
# 【应用注册表】所有应用配置的唯一来源
# ==========================================
# 格式: ["应用名"]="应用路径"
# 请在此处维护所有需要管理的应用
declare -A APP_REGISTRY=(
    ["my-project-001"]="/workstation/my-project-001"
    ["my-project-002"]="/workstation/my-project-002"
)

# 定义应用检查顺序的数组
APP_ORDER=(
    "my-project-001"
    "my-project-002"
)

# ==========================================
# 【全局目录定义】
# ==========================================
MANAGER_ROOT=$(dirname "$(readlink -f "$0")")
BACKUP_ROOT="$MANAGER_ROOT/backup"
TEMP_ROOT="$MANAGER_ROOT/temp"
PKG_ROOT="$MANAGER_ROOT/packages"
FP_ROOT="$MANAGER_ROOT/fingerprints"

# 确保基础目录存在
mkdir -p "$BACKUP_ROOT" "$TEMP_ROOT" "$PKG_ROOT" "$FP_ROOT"

# ==========================================
# 【全局变量与目录定义】
# ==========================================
APPS_CONF="$MANAGER_ROOT/apps.conf"
GLOBAL_CONF="$MANAGER_ROOT/global.conf"

# Python 指纹工具路径
FP_TOOL="$MANAGER_ROOT/fp_generator.py"

# ==========================================
# 【工具函数】执行 Python 指纹脚本
# 参数：$1=模式(generate/verify), 其余参数透传给 python 脚本
# ==========================================
run_python_fp() {
    local mode="$1"
    shift
    # 统一调用 python3，如果 python3 不存在请改为 python
    python3 "$FP_TOOL" "$mode" "$@"
}

# ==========================================
# 【工具函数】检测应用是否正在运行
# 返回值: 0 (true) 表示正在运行, 1 (false) 表示未运行
# ==========================================
check_app_status() {
    local app_path="$1"
    local is_running=false

    # 场景 1：有标准的 server.sh 脚本
    if [ -f "$app_path/server.sh" ]; then
        # 执行 status 命令并捕获输出
        local status_output
        status_output=$(bash "$app_path/server.sh" status 2>&1)

        # 优先检查是否包含 "not running" 等明确表示未运行的关键词
        if echo "$status_output" | grep -qi "not running\|not started\|stopped"; then
            is_running=false
        # 再检查是否包含表示运行的关键词
        elif echo "$status_output" | grep -qi "running\|active\|started"; then
            is_running=true
        else
            # 兜底逻辑：输出无法识别，为了安全起见，按未运行处理
            is_running=false
        fi

    # 场景 2：只有 stop.sh 和 start.sh 组合
    elif [ -f "$app_path/stop.sh" ] && [ -f "$app_path/start.sh" ]; then
        # 没有标准 status 命令，为了安全起见，保守地认为它可能在运行
        is_running=true
    fi

    # 返回结果（Bash 中 0 代表 true/成功，1 代表 false/失败）
    if [ "$is_running" = true ]; then
        return 0
    else
        return 1
    fi
}

# ==========================================
# 【内部函数 1】加载公共变量池
# ==========================================
load_global_vars() {
    # 前置检查：如果全局配置文件不存在，直接报错并退出
    if [ ! -f "$GLOBAL_CONF" ]; then
        echo "❌ 错误：全局配置文件 [$GLOBAL_CONF] 不存在，无法加载公共变量！"
        exit 1
    fi

    while IFS= read -r line || [ -n "$line" ]; do
        [[ "$line" =~ ^[[:space:]]*# ]] && continue
        [[ -z "${line// /}" ]] && continue
        if [[ "$line" =~ ^([A-Za-z_][A-Za-z0-9_]*)=\"(.*)\"$ ]]; then
            export "${BASH_REMATCH[1]}"="${BASH_REMATCH[2]}"
        fi
    done < "$GLOBAL_CONF"
}

# ==========================================
# 【内部函数 2】加载应用配置 (解析区块化变量)
# ==========================================
load_app_config() {
    local target_app="$1"
    
    # 前置检查：如果应用配置文件不存在，直接报错并退出
    if [ ! -f "$APPS_CONF" ]; then
        echo "❌ 错误：应用配置文件 [$APPS_CONF] 不存在，请先创建配置文件！"
       exit 1
    fi

    local current_name=""
    local configs=()

    while IFS= read -r line || [ -n "$line" ]; do
        # 自动清洗行尾的 Windows 回车符 (\r)
        line="${line//$'\r'/}"
        
        # 自动去除行首和行尾的空白字符（空格、制表符等）
        # 这样即使配置文件里写成 APP_NAME = "xxx" 也能正常匹配
        line="$(echo -e "${line}" | sed -e 's/^[[:space:]]*//' -e 's/[[:space:]]*$//')"

        # 跳过注释和空行
        [[ "$line" =~ ^[[:space:]]*# ]] && continue
        [[ -z "${line}" ]] && continue

        # 匹配 APP_NAME
        if [[ "$line" =~ ^APP_NAME=\"(.+)\"$ ]]; then
            if [ -n "$current_name" ] && [ "$current_name" == "$target_app" ]; then
                break
            fi
            current_name="${BASH_REMATCH[1]}"
            configs=()
            continue
        fi

        # 如果当前正在读取目标应用的配置，提取各项参数
        if [ "$current_name" == "$target_app" ]; then
            if [[ "$line" =~ ^APP_PATH=\"(.+)\"$ ]]; then
                export APP_PATH="${BASH_REMATCH[1]}"
            elif [[ "$line" =~ ^CONFIG_([0-9]+)_PATH=\"(.+)\"$ ]]; then
                local idx="${BASH_REMATCH[1]}"
                configs[$idx]="${configs[$idx]}|PATH:${BASH_REMATCH[2]}"
            elif [[ "$line" =~ ^CONFIG_([0-9]+)_TYPE=\"(.+)\"$ ]]; then
                local idx="${BASH_REMATCH[1]}"
                configs[$idx]="${configs[$idx]}|TYPE:${BASH_REMATCH[2]}"
            elif [[ "$line" =~ ^CONFIG_([0-9]+)_VERIFY_KEYS=\"(.+)\"$ ]]; then
                local idx="${BASH_REMATCH[1]}"
                configs[$idx]="${configs[$idx]}|VERIFY_KEYS:${BASH_REMATCH[2]}"
            elif [[ "$line" =~ ^CONFIG_([0-9]+)_MAPPINGS=\"(.+)\"$ ]]; then
                local idx="${BASH_REMATCH[1]}"
                configs[$idx]="${configs[$idx]}|MAPPINGS:${BASH_REMATCH[2]}"
            fi
        fi
    done < "$APPS_CONF"

    # 如果循环正常结束，但没找到目标应用，说明配置写错了或者应用名拼错了
    if [ -z "$current_name" ] || [ "$current_name" != "$target_app" ]; then
        echo "❌ 错误：在 apps.conf 中未找到应用 [$target_app]，请检查配置！"
        exit 1
    fi

    export APP_NAME="$current_name"
    export APP_CONFIGS=("${configs[@]}")
    return 0
}


# ==========================================
# 【核心功能 1】升级应用 (deploy)
# ==========================================
deploy_app() {
    local app_name="$1"
    local package_path="$PKG_ROOT/$app_name"
    local app_path="${APP_REGISTRY[$app_name]}"
    local standard_fp_file="$FP_ROOT/${app_name}.fp"
    
    # 1. 检查升级包是否存在
    if [ ! -d "$package_path" ]; then
        echo "❌ 错误：升级包目录 [$package_path] 不存在。"
        return 1
    fi

    echo "=========================================="
    echo "🚀 开始升级应用: $app_name(路径: $app_path)"
    echo "=========================================="

    # 2. 【全量备份】将整个应用目录打成压缩包，并记录备份时的指纹
    echo "💾 正在全量备份当前应用..."
    local timestamp=$(date +%Y%m%d%H%M%S)
    local backup_file="$BACKUP_ROOT/${app_name}_${timestamp}.tar.gz"
    # Python 生成的指纹文件后缀为 .fp
    local backup_fp_file="$BACKUP_ROOT/${app_name}_${timestamp}.fp"
    
    if [ -d "$app_path" ]; then
        # 打包备份
        tar -czf "$backup_file" -C "$(dirname "$app_path")" "$(basename "$app_path")"
        # 记录备份时的指纹，方便回滚时校验
        run_python_fp generate "$app_name" "$app_path" "$backup_fp_file"
        echo "✅ 备份成功：$backup_file"
        echo "✅ 备份指纹已记录：$backup_fp_file"
    else
        echo "ℹ️ 应用目录不存在，跳过备份（可能是首次部署）。"
    fi

    # 3. 停止应用
    echo "🛑 正在检查应用 [$app_name] 的运行状态..."
    if check_app_status "$app_path"; then
        echo "🚨 警告：应用 [$app_name] 当前正在运行！"
        echo "👉 为了安全起见，请手动停止应用。"
        echo "👉 确认应用完全停止后，按回车键继续..."
        read -r
    else
        echo "✅ 应用未运行，可以直接进行文件更新。"
    fi

    # 4. 同步升级包文件到应用目录
    echo "🔄 正在同步业务文件 (增量更新)..."
    
	# 进入升级包目录，查找所有文件
    (
        cd "$package_path" || exit 1
        # 使用 find 查找所有文件（排除目录），-print0 处理文件名带空格的情况
        find . -type f -print0 | while IFS= read -r -d '' file; do
            # 获取目标文件的完整路径
            target_file="$app_path/$file"
            target_dir=$(dirname "$target_file")
            
            # 确保目标目录存在
            mkdir -p "$target_dir"
            
            # 执行复制并打印日志
            # %s 会被替换为文件名
            printf "   📄 更新: %s\n" "$file"
            cp "$file" "$target_file"
        done
    )
    
    # 5. 处理配置文件
    echo " Todo 实现配置文件处理"

    
    # 6. 基于新指纹，清理多余文件
    echo "🧹 开始清理多余文件..."
    if [ ! -f "$standard_fp_file" ]; then
        echo "   ⚠️ 警告：指纹文件 [$standard_fp_file] 不存在，将跳过多余文件清理步骤。"
    else
        run_python_fp "clean" "$app_name" "$app_path" "$standard_fp_file"
        
        # 检查 Python 脚本的执行结果
        if [ $? -eq 0 ]; then
            echo "   ✅ 多余文件清理完毕。"
        else
            echo "   ❌ 清理多余文件时发生异常，请检查上方报错信息。"
            # 如果需要，这里可以加上 exit 1 来终止整个部署流程
        fi
    fi
    
    # 7. 【指纹校验】升级成功后，校验指纹库
    if [ ! -f "$standard_fp_file" ]; then
        echo "   ⚠️ 警告：指纹文件 [$standard_fp_file] 不存在，将跳指纹校验步骤。"
    else
        if run_python_fp verify "$app_name" "$app_path" "$standard_fp_file"; then
            echo "📝 指纹校验通过，版本符合预期。"
        else
            echo "🚨 警告：应用已启动，但指纹校验未通过！"
            echo "🚨 原因：当前文件与指纹库中的标准指纹不匹配。"
            echo "🚨 处理：请人工排查，或确认是否需要手动更新指纹库。"
        fi
    fi
    
    # 8. 提示人工启动应用
    echo "👉 请检查确认无误后，手动执行启动命令："
    if [ -f "$app_path/server.sh" ]; then
        echo "   bash $app_path/server.sh start"
    elif [ -f "$app_path/start.sh" ]; then
        echo "   bash $app_path/start.sh"
    else
        echo "   (未找到标准的启动脚本，请自行启动应用)"
    fi

    echo "🎉 $app_name 升级成功！"
}

# ==========================================
# 【核心功能 2】校验应用是否为最新 (check)
# ==========================================
check_app() {
    local app_name="$1"
    
    # 从注册表中获取路径
    local app_path="${APP_REGISTRY[$app_name]}"
    local standard_fp_file="$FP_ROOT/${app_name}.fp"
    
    echo "=========================================="
    echo "🔎 正在校验应用: $app_name"
    echo "=========================================="

    if [ ! -f "$standard_fp_file" ]; then
        echo "   ⚠️ 指纹文件 [$standard_fp_file] 不存在。"
        return 1
    fi

    run_python_fp verify "$app_name" "$app_path" "$standard_fp_file"
}

# ==========================================
# 【核心功能 3】校验所有应用是否为最新 (checkAll)
# ==========================================
check_all_app() {
    echo "🔍 开始检查所有注册应用..."

    local failed_count=0
    for app_name in "${APP_ORDER[@]}"; do
        local app_path="${APP_REGISTRY[$app_name]}"
        if [ -d "$app_path" ]; then
            check_app "$app_name" "$app_path"
	        # 检查上一条命令的退出状态码
            if [ $? -ne 0 ]; then
               failed_count=$((failed_count + 1))
            fi
            echo "----------------------------------------"
        else
            echo "⚠️ 应用 [$app_name] 目录 [$app_path] 不存在，跳过检查。"
        fi
        echo "------------------------------------------"
    done
    
    echo ""
    if [ $failed_count -eq 0 ]; then
        echo "🎉 恭喜！所有应用的指纹校验全部通过！"
        exit 0
    else
        echo "❌ 所有应用，共有 [$failed_count] 个应用指纹校验失败，请检查上方输出！"
        exit 1
    fi
}

# ==========================================
# 【核心功能 4】回滚应用 (rollback)
# ==========================================
rollback_app() {
    local app_name="$1"
    # 从注册表中获取路径
    local app_path="${APP_REGISTRY[$app_name]}"

    echo "=========================================="
    echo "⏪ 开始回滚应用: $app_name(路径：$app_path)"
    echo "=========================================="

    # 1. 查找最近一次的备份文件
    local latest_backup=$(ls -t "$BACKUP_ROOT/${app_name}"_*.tar.gz 2>/dev/null | head -n 1)
    local latest_fp_file="${latest_backup%.tar.gz}.fp"

    if [ -z "$latest_backup" ] || [ ! -f "$latest_backup" ]; then
        echo "❌ 错误：未找到 [$app_name] 的备份文件，无法回滚！"
        exit 1
    fi

    echo "💾 找到最近一次备份：$latest_backup"

	# 2. 检查当前应用是否正在运行（提示用户手动停止）
	echo "⚠️ 正在检查应用 [$app_name] 的运行状态..."
    if check_app_status "$app_path"; then
        echo "🚨 警告：应用 [$app_name] 当前正在运行！"
        echo "👉 为了安全起见，请手动停止应用。"
        echo "👉 确认应用完全停止后，按回车键继续..."
        read -r
    else
        echo "✅ 应用未运行，可以直接进行文件更新。"
    fi
	
    # 3. 将当前文件移入临时目录
    echo "🧹 正在将当前文件移入回收站..."
    local timestamp=$(date +%Y%m%d%H%M%S)
    local rollback_dir="$TEMP_ROOT/${app_name}_rollback_${timestamp}"
    
    # 4. 检查隔离目录下是否已经有同名目录，如果有，提示人工处理
    if [ -d "$rollback_dir" ]; then
        echo "❌ 目录 [$rollback_dir] 已存在，请人工确认并处理后重试！"
        exit 1
    fi
    mkdir -p "$rollback_dir"
    
    if [ -d "$app_path" ] && [ "$(ls -A "$app_path" 2>/dev/null)" ]; then
        mv "$app_path"/* "$rollback_dir/" 2>/dev/null || true
        echo "✅ 当前文件已安全移入回收站：$rollback_dir"
    fi

    # 5. 解压备份
    echo "⏪ 正在解压备份文件..."
    tar -xzf "$latest_backup" -C "$(dirname "$app_path")"
    echo "✅ 文件还原完成。"

    # 6. 校验回滚后的指纹
    echo "🔍 正在校验回滚后的应用指纹..."
    if [ -f "$latest_fp_file" ]; then
        if run_python_fp verify "$app_name" "$app_path" "$latest_fp_file"; then
            echo "📝 回滚成功，指纹校验通过。"
        else
            echo "🚨 警告：回滚后指纹校验未通过，请人工排查！"
        fi
    else
        echo "⚠️ 未找到备份时的指纹文件，跳过指纹校验。"
    fi
	
	# 7. 提示用户手动启动
    echo "=========================================="
    echo "🎉 文件回滚操作已完成！"
    echo "👉 请检查确认无误后，手动执行启动命令："
    echo "=========================================="

}


# ==========================================
# 主程序入口
# ==========================================
case "$1" in
    deploy)
        if [ -z "$2" ]; then
            echo "❌ 用法: $0 deploy <app_name>"
            exit 1
        fi
        # 校验1：检查应用是否在注册表中
        if [[ -z "${APP_REGISTRY[$2]}" ]]; then
            echo "❌ 错误：应用 [$2] 未在注册表中定义，操作已终止。"
            exit 1
        fi
        # 校验2：检查应用路径是否真实存在（deploy允许首次部署，但注册表路径必须合法）
        app_path="${APP_REGISTRY[$2]}"
        if [ ! -d "$app_path" ] && [ ! -e "$app_path" ]; then
            echo "⚠️ 警告：应用 [$2] 的注册路径 [$app_path] 不存在，将执行首次部署。"
        fi
        deploy_app "$2"
        ;;
    check)
        if [ -z "$2" ]; then
            echo "❌ 用法: $0 check <app_name>"
            exit 1
        fi
        # 校验1：检查应用是否在注册表中
        if [[ -z "${APP_REGISTRY[$2]}" ]]; then
            echo "❌ 错误：应用 [$2] 未在注册表中定义，操作已终止。"
            exit 1
        fi
        # 校验2：检查应用路径是否存在
        app_path="${APP_REGISTRY[$2]}"
        if [ ! -d "$app_path" ]; then
            echo "❌ 错误：应用 [$2] 的目录 [$app_path] 不存在，无法校验。"
            exit 1
        fi
        check_app "$2"
        ;;
    check_all)
        check_all_app
        ;;
    rollback)
        if [ -z "$2" ]; then
            echo "❌ 用法: $0 rollback <app_name>"
            exit 1
        fi
        # 校验1：检查应用是否在注册表中
        if [[ -z "${APP_REGISTRY[$2]}" ]]; then
            echo "❌ 错误：应用 [$2] 未在注册表中定义，操作已终止。"
            exit 1
        fi
        # 校验2：检查应用路径是否存在
        app_path="${APP_REGISTRY[$2]}"
        if [ ! -d "$app_path" ]; then
            echo "❌ 错误：应用 [$2] 的目录 [$app_path] 不存在，无法回滚。"
            exit 1
        fi
        rollback_app "$2"
        ;;
    *)
        echo "📖 用法:"
        echo "   升级应用: $0 deploy <app_name> <package_name>"
        echo "   校验应用: $0 check <app_name>"
        echo "   批量校验: $0 check_all"
        echo "   回滚应用: $0 rollback <app_name>"
        exit 1
        ;;
esac