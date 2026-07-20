#!/usr/bin/env python3
###############################################################################
# 脚本名称：fp_generator.py
# 描述：跨平台指纹生成核心工具（Linux / Windows 通用）
# 功能：根据应用中配置的指纹规则生成指纹文件
# 功能：根据指纹文件进行校验
###############################################################################

import os
import sys
import hashlib
import glob
import json
import time
import shutil

# ==========================================
# 【核心规则】应用的指纹规则定义
# ==========================================
FP_RULES = {
    "my-project-01": [
        "builder",
        "dist",
        "lib",
        "mapper",
        "application.yml",
        "logback-spring.xml",
        "server.sh"
    ]
}

def calc_single_md5(file_path):
    """
    计算单个文件的 MD5 值
    注意：这里使用 'rb' (二进制读取) 模式，确保计算结果与 Linux 的 md5sum 命令完全一致
    """
    hash_md5 = hashlib.md5()
    try:
        with open(file_path, "rb") as f:
            # 分块读取，防止大文件占用过多内存
            for chunk in iter(lambda: f.read(4096), b""):
                hash_md5.update(chunk)
        return hash_md5.hexdigest()
    except Exception as e:
        print(f"WARNING: Failed to read file [{file_path}]: {e}", file=sys.stderr)
        return None

def get_matched_files(base_path, rule):
    """
    根据规则在指定目录下匹配文件
    增强逻辑：支持匹配目录，如果 rule 是目录，则递归获取目录下所有文件
    """
    matched_files = []
    pattern = os.path.join(base_path, rule)
    
    # 情况1：规则本身就是一个存在的目录 (例如规则写了 "config")
    if os.path.isdir(pattern):
        for root, dirs, files in os.walk(pattern):
            for file in files:
                matched_files.append(os.path.join(root, file))
        return matched_files

    # 情况2：规则是通配符或具体文件 (例如 "*.jar" 或 "config/*.yml")
    if "**" in rule:
        matched = glob.glob(pattern, recursive=True)
    else:
        matched = glob.glob(pattern)
    
    # 过滤掉目录，只保留文件
    return [f for f in matched if os.path.isfile(f)]

def collect_file_details(base_path, app_name):
    """核心函数：收集所有匹配文件的明细 MD5"""
    if app_name not in FP_RULES:
        print(f"ERROR: Fingerprint rule not found for application [{app_name}]!")
        sys.exit(1)
    
    if not os.path.isdir(base_path):
        print(f"ERROR: Path [{base_path}] does not exist or is not a directory!")
        sys.exit(1)

    rules = FP_RULES[app_name]
    file_details = {}

    print(f"Scanning directory: {base_path} for application: {app_name}")
    for rule in rules:
        files = get_matched_files(base_path, rule)
        if not files and os.path.exists(os.path.join(base_path, rule)) == False:
             print(f"WARNING: Rule '{rule}' matched 0 files and is not a direct path.")
        
        for file_path in files:
            md5 = calc_single_md5(file_path)
            if md5:
                # 使用相对于基础路径的文件名作为 Key
                relative_path = os.path.relpath(file_path, base_path)
                file_details[relative_path] = md5

    if not file_details:
        print(f"ERROR: No files matched the rules in path [{base_path}]!")
        sys.exit(1)
    
    return file_details

def calc_total_fingerprint(file_details):
    """根据文件明细字典，计算总的校验指纹"""
    # 创建一个新字典，将所有文件路径中的 '\' 替换为 '/'
    normalized_details = {k.replace('\\', '/'): v for k, v in file_details.items()}
    
    # 对路径进行排序，确保顺序一致
    sorted_items = sorted(normalized_details.items())
    
    # 拼接字符串并计算哈希
    combined_str = "\n".join([f"{name}:{md5}" for name, md5 in sorted_items])
    return hashlib.md5(combined_str.encode('utf-8')).hexdigest()

def generate_fingerprint(base_path, app_name, output_file):
    """生成指纹：将明细和总指纹写入 JSON 文件"""
    file_details = collect_file_details(base_path, app_name)
    total_fp = calc_total_fingerprint(file_details)

    fp_data = {
        "application": app_name,
        "total_fingerprint": total_fp,
        "file_count": len(file_details),
        "details": file_details
    }

    try:
        # 确保输出路径的目录存在
        os.makedirs(os.path.dirname(output_file) if os.path.dirname(output_file) else '.', exist_ok=True)
        
        with open(output_file, "w") as f:
            json.dump(fp_data, f, indent=4)
        
        # 打印绝对路径
        abs_output_path = os.path.abspath(output_file)
        print(f"SUCCESS: Fingerprint generated!")
        print(f"Target App: {app_name}")
        print(f"Saved Path: {abs_output_path}") 
        print(f"Total Hash: {total_fp}")
        
    except Exception as e:
        print(f"ERROR: Failed to write fingerprint file: {e}", file=sys.stderr)
        sys.exit(1)

def verify_fingerprint(base_path, app_name, fp_file_path):
    """校验指纹：对比当前目录与指纹文件"""
    if not os.path.exists(fp_file_path):
        print(f"ERROR: Fingerprint file not found: {fp_file_path}")
        sys.exit(1)

    with open(fp_file_path, "r") as f:
        expected_data = json.load(f)
    
    expected_total = expected_data["total_fingerprint"]
    expected_details = expected_data["details"]
    
    current_details = collect_file_details(base_path, app_name)
    current_total = calc_total_fingerprint(current_details)

    if current_total == expected_total:
        print(f"SUCCESS: Fingerprint verification passed for [{app_name}].")
        print(f"Expected Total: {expected_total}")
        print(f"Current Total:  {current_total}")
        sys.exit(0)

    print(f"FAILURE: Fingerprint verification failed for [{app_name}]!")
    print(f"Expected Total: {expected_total}")
    print(f"Current Total: {current_total}")
    print("\n--- Detailed Mismatch Analysis (Grouped by Directory) ---")

    # --- 1. 核心修复：统一路径分隔符 ---
    # 无论指纹文件是在 Windows 还是 Linux 生成的，都强制把路径里的 '\' 换成 '/'
    # 这样能确保后续的目录提取逻辑在任何系统上都能正常工作
    expected_details = {k.replace('\\', '/'): v for k, v in expected_details.items()}
    current_details = {k.replace('\\', '/'): v for k, v in current_details.items()}

    # --- 2. 收集所有差异文件 ---
    new_files = set(current_details.keys()) - set(expected_details.keys())
    missing_files = set(expected_details.keys()) - set(current_details.keys())
    modified_files = {}
    
    for filename in expected_details:
        if filename in current_details and current_details[filename] != expected_details[filename]:
            modified_files[filename] = {
                "expected": expected_details[filename],
                "current": current_details[filename]
            }

    # --- 3. 按目录归类差异文件 ---
    def group_by_dir(file_set):
        groups = {}
        for file_path in file_set:
            # 使用 os.path.dirname 提取目录名
            # 如果目录名为空，说明是根目录下的文件，用 '.' 表示
            dir_name = os.path.dirname(file_path) or "."
            if dir_name not in groups:
                groups[dir_name] = []
            # 只存文件名，不存完整路径
            groups[dir_name].append(os.path.basename(file_path))
        return groups

    new_files_grouped = group_by_dir(new_files)
    missing_files_grouped = group_by_dir(missing_files)
    modified_files_grouped = group_by_dir(modified_files.keys())

    # --- 4. 按目录分组打印 ---
    def print_grouped_files(title, grouped_files, is_modified=False):
        if not grouped_files:
            return
        print(f"\n{title}:")
        # 对目录名排序，保证输出顺序一致
        for dir_name in sorted(grouped_files.keys()):
            files = sorted(grouped_files[dir_name]) # 对文件名也排序
            file_list_str = ", ".join(files)
            print(f"  [{dir_name}/]")
            print(f"    {file_list_str}")
            
            # 如果是修改的文件，在文件列表下方，逐个打印 MD5 对比
            if is_modified:
                for f in files:
                    # 重新拼接出完整路径，用于查找 MD5
                    full_path = f"{dir_name}/{f}" if dir_name != "." else f
                    print(f"    └── {f}:")
                    print(f"        Expected MD5: {modified_files[full_path]['expected']}")
                    print(f"        Current MD5:  {modified_files[full_path]['current']}")

    print_grouped_files("NEW FILES DETECTED", new_files_grouped)
    print_grouped_files("MISSING FILES", missing_files_grouped)
    print_grouped_files("MODIFIED FILES", modified_files_grouped, is_modified=True)
    sys.exit(1)
	
def clean_obsolete_files(base_path, app_name, fp_file_path, dry_run=False):
    """清理多余文件：将不在指纹文件中的文件移动到 _obsolete 目录"""
    if not os.path.exists(fp_file_path):
        print(f"ERROR: Fingerprint file not found: {fp_file_path}")
        sys.exit(1)
    # 1. 读取指纹文件中的预期数据
    with open(fp_file_path, "r") as f:
        expected_data = json.load(f)
    expected_details = expected_data["details"]

    # 2. 获取当前目录的实际文件详情
    current_details = collect_file_details(base_path, app_name)
    
    # 3. 统一路径分隔符，确保跨平台比对绝对一致
    expected_details = {k.replace('\\', '/'): v for k, v in expected_details.items()}
    current_details = {k.replace('\\', '/'): v for k, v in current_details.items()}

    # 4. 通过字典的键（Key，即文件路径）做集合差集运算，找出多余文件
    obsolete_paths = set(current_details.keys()) - set(expected_details.keys())
    
    if not obsolete_paths:
        print(f"SUCCESS: No obsolete files found for [{app_name}].")
        return

    # 5. 创建用于存放多余文件的目录
    timestamp = time.strftime("%Y%m%d_%H%M%S")
    obsolete_dir = os.path.join(base_path, f"_obsolete_{timestamp}")
    os.makedirs(obsolete_dir, exist_ok=True)
    
    print(f"🧹 Found {len(obsolete_paths)} obsolete file(s). Moving them to [{obsolete_dir}]...")
    # 6. 移动多余文件
    for relative_path in sorted(obsolete_paths):
        source_path = os.path.join(base_path, relative_path)
        target_path = os.path.join(obsolete_dir, relative_path)
        
        if dry_run:
            print(f"   [DRY RUN] Would move: {relative_path}")
            continue
        
        # 确保目标目录存在
        target_dir = os.path.dirname(target_path)
        os.makedirs(target_dir, exist_ok=True)
        
        # 移动文件
        shutil.move(source_path, target_path)
        print(f"   🗑️  Moved: {relative_path}")

    print(f"✅ Cleanup complete. {len(obsolete_paths)} file(s) processed.")

# ==========================================
# 主程序入口
# ==========================================
if __name__ == "__main__":
    # 详细的参数说明
    if len(sys.argv) < 2:
        print("Usage:")
        print("  Generate: python3 fp_manager.py generate <app_name> <dir_path> [output_fp_file]")
        print("  Verify:   python3 fp_manager.py verify <app_name> <dir_path> <fp_file>")
        print("")
        print("Arguments:")
        print("  <app_name>       : Application name defined in FP_RULES (e.g., dsms-command)")
        print("  <dir_path>       : The root directory of the application to scan")
        print("  [output_fp_file] : (Optional) Path to save the fingerprint file. Default: <app_name>.fp")
        print("  <fp_file>        : Path to the existing fingerprint file for verification")
        print("")
        print("Example:")
        print("  python3 fp_manager.py generate dsms-command ./dsms-command_v1.0")
        print("  python3 fp_manager.py verify dsms-command /opt/apps/dsms-command dsms-command.fp")
        sys.exit(1)

    mode = sys.argv[1]

    if mode == "generate":
        if len(sys.argv) != 4 and len(sys.argv) != 5:
            print("ERROR: Invalid arguments for generate mode.")
            sys.exit(1)
        app_name = sys.argv[2]
        dir_path = sys.argv[3]
        output_file = sys.argv[4] if len(sys.argv) == 5 else f"{app_name}.fp"
        generate_fingerprint(dir_path, app_name, output_file)

    elif mode == "verify":
        if len(sys.argv) != 5:
            print("ERROR: Invalid arguments for verify mode.")
            sys.exit(1)
        app_name = sys.argv[2]
        dir_path = sys.argv[3]
        fp_file = sys.argv[4]
        verify_fingerprint(dir_path, app_name, fp_file)

    elif mode == "clean":
        if len(sys.argv) != 5 and len(sys.argv) != 6:
            print("ERROR: Invalid arguments for clean mode.")
            print("Usage: python3 fp_manager.py clean <app_name> <dir_path> <fp_file> [--dry-run]")
            sys.exit(1)
        app_name = sys.argv[2]
        dir_path = sys.argv[3]
        fp_file = sys.argv[4]
        is_dry_run = "--dry-run" in sys.argv
        
        clean_obsolete_files(dir_path, app_name, fp_file, dry_run=is_dry_run)
    else:
        print(f"ERROR: Unknown mode '{mode}'. Use 'generate' or 'verify'.")
        sys.exit(1)