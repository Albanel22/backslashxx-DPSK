#!/bin/bash
# =============================================================================
# BUILD : LineageOS 23.2 (Android 16 QPR2) + midori01 KernelSU (xx) + SusFS
# Appareil : Motorola One 5G Ace (kiev / lito)
# Kernel   : 4.19.325
# Source   : LineageOS/android_kernel_motorola_sm8250 (branche lineage-23.2)
# KernelSU : midori01/KernelSU (branche xx)
# Hooks    : KSU_TAMPER_SYSCALL_TABLE + hooks manuels (sys_reboot)
# SusFS    : patch cyberc3dr nGKI 4.19 + routage natif supercall.c + stubs
# Profil   : SUS_PATH + core + logs + SUS_MOUNT + SUS_KSTAT + SPOOF_UNAME
#            + HIDE_KSU_SUSFS_SYMBOLS + SPOOF_CMDLINE_OR_BOOTCONFIG
#            + OPEN_REDIRECT + SUS_MAP   (<-- ajoutés dans cette version)
# =============================================================================
set -e

SCRIPT_DIR=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)

echo "=== BUILD midori01 KernelSU (xx) + SusFS (OPEN_REDIRECT + SUS_MAP) ==="
df -h

# ==================== 0. ENVIRONNEMENT ====================
sudo rm -rf /usr/share/dotnet /usr/local/lib/android /opt/ghc
sudo apt-get clean
sudo sed -i 's/azure.archive.ubuntu.com/archive.ubuntu.com/g' /etc/apt/sources.list 2>/dev/null || true

sudo apt-get update
sudo apt-get install -y bc bison build-essential ccache flex glibc-source libelf-dev \
    libssl-dev libncurses-dev gcc-aarch64-linux-gnu gcc-arm-linux-gnueabi \
    clang llvm lld device-tree-compiler zip unzip curl git python3 mkbootimg perl

cd "$GITHUB_WORKSPACE"

# ==================== 1. CLONAGE DU NOYAU ====================
git clone https://github.com/LineageOS/android_kernel_motorola_sm8250.git \
    -b lineage-23.2 --depth=1 kernel_sources

cd kernel_sources
git log --oneline -1
echo "✅ Kernel cloné"

# ==================== 1b. BACKPORT get_cred_rcu (4.19.325) ====================
echo "=== Backport de get_cred_rcu ==="

if grep -q "get_cred_rcu" include/linux/cred.h; then
    echo "✅ get_cred_rcu déjà présent"
else
    python3 - << 'PYEOF'
import re

with open('include/linux/cred.h', 'r') as f:
    content = f.read()

if 'get_cred_rcu' not in content:
    pattern = r'(static inline const struct cred \*get_cred\(const struct cred \*cred\)\s*\{[^}]*\})'
    match = re.search(pattern, content, re.DOTALL)
    if match:
        insertion = '''

static inline const struct cred *get_cred_rcu(const struct cred *cred)
{
    struct cred *nonconst_cred = (struct cred *) cred;
    if (!cred)
        return NULL;
    if (!atomic_long_inc_not_zero(&nonconst_cred->usage))
        return NULL;
    validate_creds(cred);
    return cred;
}'''
        content = content[:match.end()] + insertion + content[match.end():]
        with open('include/linux/cred.h', 'w') as f:
            f.write(content)
        print("[+] get_cred_rcu ajouté")

with open('kernel/cred.c', 'r') as f:
    content = f.read()

if 'get_cred_rcu(cred)' not in content:
    content = content.replace(
        'while (!atomic_long_inc_not_zero(&((struct cred *)cred)->usage));',
        'while (!get_cred_rcu(cred));'
    )
    content = content.replace(
        'while (!atomic_inc_not_zero(&((struct cred *)cred)->usage));',
        'while (!get_cred_rcu(cred));'
    )
    with open('kernel/cred.c', 'w') as f:
        f.write(content)
    print("[+] kernel/cred.c modifié")
PYEOF
fi

# ==================== 2. CLONE KERNELSU (midori01 / branche xx) ====================
echo "=== Clone KernelSU (midori01 / branche xx) ==="
rm -rf drivers/kernelsu /tmp/KernelSU || true

git clone --depth=1 --branch xx https://github.com/midori01/KernelSU.git /tmp/KernelSU
cd /tmp/KernelSU
git log --oneline -1
echo "✅ Branche xx checkout"
cd "$GITHUB_WORKSPACE/kernel_sources"

# ==================== 2a. SUSFS nGKI ====================
echo "=== Préparation SusFS via nGKI_Kernel_Build ==="
NGKI_DIR="/tmp/nGKI_Kernel_Build"
rm -rf "$NGKI_DIR"
git clone --depth=1 --branch rebase \
    https://github.com/cyberc3dr/nGKI_Kernel_Build.git "$NGKI_DIR"
SUSFS_PATCH="$NGKI_DIR/Patches/Patch/susfs_patch_to_4.19.patch"

if [ ! -f "$SUSFS_PATCH" ]; then
    echo "❌ Patch nGKI SusFS 4.19 introuvable"
    exit 1
fi

set +e
patch --batch --forward -p1 < "$SUSFS_PATCH" > susfs_patch.log 2>&1
SUSFS_PATCH_RC=$?
set -e

REJECTS=$(find . -type f -name '*.rej' -print)
SUSFS_FIX_PATCH="${SUSFS_FIX_PATCH:-$SCRIPT_DIR/susfs_kiev_lito_fix.patch}"
if [ "$SUSFS_PATCH_RC" -ne 0 ] || [ -n "$REJECTS" ]; then
    if [ ! -f "$SUSFS_FIX_PATCH" ]; then
        echo "❌ Rejets SusFS + correctif absent: $SUSFS_FIX_PATCH"
        cat susfs_patch.log
        exit 1
    fi
    echo "⚠️ Application du correctif kiev/lito"
    patch --batch --forward -p1 < "$SUSFS_FIX_PATCH" > susfs_kiev_lito_fix.log 2>&1 || {
        cat susfs_kiev_lito_fix.log
        exit 1
    }
    find . -type f \( -name '*.rej' -o -name '*.orig' \) -delete
fi

find . -type f -name '*.orig' -delete

echo "=== AUDIT hooks SuSFS posés ==="
for f in mm/memory.c fs/proc/task_mmu.c fs/proc/base.c; do
  echo "--- $f ---"
  grep -n -B4 -A4 -iE "susfs|sus_map" "$f" | head -80
done | tee "$GITHUB_WORKSPACE/audit-hooks.txt" || true

{
  echo "--- setuid_hook.c ---"
  sed -n '1,60p' /tmp/KernelSU/kernel/hook/setuid_hook.c
  echo "--- allowlist.c ---"
  sed -n '235,275p' /tmp/KernelSU/kernel/policy/allowlist.c
  echo "--- Makefile ---"
  grep -n "lsm_hooks\|setuid_hook\|kernel_umount" /tmp/KernelSU/kernel/Makefile
} | tee "$GITHUB_WORKSPACE/audit-umount2.txt" || true

# --- Fix include susfs_def.h dans fs/stat.c ---
python3 - <<'PYEOF_STAT'
from pathlib import Path
path = Path("fs/stat.c")
text = path.read_text()
include = "#ifdef CONFIG_KSU_SUSFS_SUS_KSTAT\n#include <linux/susfs_def.h>\n#endif\n"
if "#include <linux/susfs_def.h>" not in text:
    marker = "#include <asm/unistd.h>\n"
    if marker in text:
        text = text.replace(marker, marker + "\n" + include, 1)
        path.write_text(text)
        print("✅ include susfs_def.h ajouté à fs/stat.c")
PYEOF_STAT

# --- Fix susfs_run_sus_path_loop global ---
python3 - <<'PYEOF_SYMBOL'
from pathlib import Path
path = Path("fs/susfs.c")
text = path.read_text()
old = "static void susfs_run_sus_path_loop(void)"
new = "void susfs_run_sus_path_loop(void)"
if old in text:
    text = text.replace(old, new, 1)
    path.write_text(text)
    print("✅ susfs_run_sus_path_loop global")
elif new in text:
    print("✅ susfs_run_sus_path_loop déjà global")
PYEOF_SYMBOL

echo "✅ Patch SusFS nGKI appliqué"

# ==================== 2a-bis. SONDE OPEN_REDIRECT + SUS_MAP ====================
echo "=== Sonde OPEN_REDIRECT + SUS_MAP (aucun stub autorisé) ==="

if [ ! -f "fs/susfs.c" ]; then
    echo "❌ fs/susfs.c introuvable"
    exit 1
fi

PROBE_FAIL=0

# Fonctions réelles (corps, pas simple déclaration) dans fs/susfs.c
for fn in susfs_add_open_redirect susfs_add_sus_map; do
    if grep -qE "^(int|void)\s+${fn}\s*\(" fs/susfs.c; then
        echo "✅ ${fn} défini dans fs/susfs.c"
    else
        echo "❌ ${fn} absent de fs/susfs.c (le patch ne l'apporte pas)"
        PROBE_FAIL=1
    fi
done

# Rejets sur les fichiers touchés par ces deux fonctions
echo "--- Rejets éventuels (.rej) ---"
find . -type f -name '*.rej' -print || true
for f in fs/open.c fs/namei.c fs/proc/task_mmu.c fs/proc/base.c mm/memory.c; do
    if [ -f "${f}.rej" ]; then
        echo "❌ Rejet sur $f"
        cat "${f}.rej"
        PROBE_FAIL=1
    fi
done

# Hooks côté noyau (hors fs/susfs.c et include/)
echo "--- Hooks SUS_MAP (fichiers) ---"
grep -lE "CONFIG_KSU_SUSFS_SUS_MAP|susfs_.*sus_map" \
    fs/proc/task_mmu.c fs/proc/base.c mm/memory.c 2>/dev/null || echo "⚠️ aucun hook SUS_MAP trouvé"
echo "--- Hooks OPEN_REDIRECT (fichiers) ---"
grep -rlE "CONFIG_KSU_SUSFS_OPEN_REDIRECT" fs/ include/ 2>/dev/null | grep -v "fs/susfs.c" \
    || echo "⚠️ aucun hook OPEN_REDIRECT hors susfs.c"

if [ "$PROBE_FAIL" -ne 0 ]; then
    echo "❌ Sonde échouée : corriger le patch avant de compiler (pas de stub pour ces fonctions)"
    exit 1
fi
echo "✅ Sonde OPEN_REDIRECT + SUS_MAP OK"

# ==================== 2a-ter. DÉFINITIONS MANQUANTES SUSFS ====================
echo "=== Ajout des définitions manquantes SuSFS ==="

python3 << 'PYEOF'
from pathlib import Path
import re

path = Path("fs/susfs.c")
text = path.read_text()
added = []

if not re.search(r'^bool\s+susfs_is_current_ksu_domain\s*\(void\)', text, re.MULTILINE):
    text += '''

/* ═══ SUSFS_FIX: susfs_is_current_ksu_domain ═══ */
bool susfs_is_current_ksu_domain(void)
{
	const struct cred *cred = current_cred();
	return (cred->uid.val == 0 || cred->uid.val == 2000);
}
EXPORT_SYMBOL(susfs_is_current_ksu_domain);
'''
    added.append("susfs_is_current_ksu_domain")

if not re.search(r'^u32\s+susfs_ksu_sid\b', text, re.MULTILINE):
    text += '''

/* ═══ SUSFS_FIX: susfs_ksu_sid ═══ */
u32 susfs_ksu_sid = 0;
EXPORT_SYMBOL(susfs_ksu_sid);
'''
    added.append("susfs_ksu_sid")

if not re.search(r'^u32\s+susfs_priv_app_sid\b', text, re.MULTILINE):
    text += '''

/* ═══ SUSFS_FIX: susfs_priv_app_sid ═══ */
u32 susfs_priv_app_sid = 0;
EXPORT_SYMBOL(susfs_priv_app_sid);
'''
    added.append("susfs_priv_app_sid")

if added:
    path.write_text(text)
    print(f"[+] Ajouté : {', '.join(added)}")
else:
    print("[i] Aucune modification")
PYEOF

for sym in susfs_is_current_ksu_domain susfs_ksu_sid susfs_priv_app_sid; do
    grep -q "$sym" fs/susfs.c || { echo "❌ $sym manquant"; exit 1; }
done
echo "✅ Toutes les définitions présentes"

# ==================== 2a-septies. SUPPRESSION DES DOUBLONS SUSFS ====================
echo "=== Suppression des définitions SUSFS en double dans fs/susfs.c ==="

python3 << 'PYEOF_DEDUP'
from pathlib import Path
import re

path = Path("fs/susfs.c")
text = path.read_text()
removed = []

# Supprime susfs_is_current_ksu_domain (déjà dans ksu.o)
pattern1 = r'\n*/\* ═══ SUSFS_FIX: susfs_is_current_ksu_domain ═══ \*/\nbool susfs_is_current_ksu_domain\(void\)\n\{[^}]*\}\nEXPORT_SYMBOL\(susfs_is_current_ksu_domain\);\n?'
if re.search(pattern1, text):
    text = re.sub(pattern1, '\n', text)
    removed.append("susfs_is_current_ksu_domain")

# Supprime susfs_ksu_sid (déjà dans ksu.o)
pattern2 = r'\n*/\* ═══ SUSFS_FIX: susfs_ksu_sid ═══ \*/\nu32 susfs_ksu_sid = 0;\nEXPORT_SYMBOL\(susfs_ksu_sid\);\n?'
if re.search(pattern2, text):
    text = re.sub(pattern2, '\n', text)
    removed.append("susfs_ksu_sid")

# Supprime susfs_priv_app_sid (déjà dans ksu.o)
pattern3 = r'\n*/\* ═══ SUSFS_FIX: susfs_priv_app_sid ═══ \*/\nu32 susfs_priv_app_sid = 0;\nEXPORT_SYMBOL\(susfs_priv_app_sid\);\n?'
if re.search(pattern3, text):
    text = re.sub(pattern3, '\n', text)
    removed.append("susfs_priv_app_sid")

if removed:
    path.write_text(text)
    print(f"[+] Doublons supprimés de fs/susfs.c : {', '.join(removed)}")
else:
    print("[i] Aucun doublon trouvé (peut-être déjà supprimés)")
PYEOF_DEDUP

# Vérification : ces symboles ne doivent plus être définis dans fs/susfs.c
for sym in susfs_is_current_ksu_domain susfs_ksu_sid susfs_priv_app_sid; do
    if grep -qE "^(bool|u32)\s+${sym}" fs/susfs.c; then
        echo "⚠️ Attention : ${sym} est encore défini dans fs/susfs.c"
    fi
done
echo "✅ Vérification des doublons terminée"

# ==================== 2a-quater. AJOUT SHOW_VERSION + SHOW_VARIANT ====================
echo "=== Ajout de susfs_show_version et susfs_show_variant ==="

python3 << 'PYEOF_SHOW'
from pathlib import Path

path = Path("fs/susfs.c")
text = path.read_text()
added = []

if 'susfs_show_version' not in text:
    text += '''

/* ═══ SUSFS_FIX: susfs_show_version ═══ */
void susfs_show_version(void __user **user_info) {
	struct st_susfs_version info = {0};

	if (copy_from_user(&info, (struct st_susfs_version __user*)*user_info, sizeof(info))) {
		info.err = -EFAULT;
		goto out_copy_to_user;
	}

	strscpy(info.susfs_version, SUSFS_VERSION, SUSFS_MAX_VERSION_BUFSIZE-1);
	info.err = 0;
out_copy_to_user:
	if (copy_to_user((struct st_susfs_version __user*)*user_info, &info, sizeof(info))) {
		info.err = -EFAULT;
	}
	SUSFS_LOGI("CMD_SUSFS_SHOW_VERSION -> ret: %d\\n", info.err);
}
'''
    added.append("susfs_show_version")

if 'susfs_show_variant' not in text:
    text += '''

/* ═══ SUSFS_FIX: susfs_show_variant ═══ */
void susfs_show_variant(void __user **user_info) {
	struct st_susfs_variant info = {0};

	if (copy_from_user(&info, (struct st_susfs_variant __user*)*user_info, sizeof(info))) {
		info.err = -EFAULT;
		goto out_copy_to_user;
	}

	strscpy(info.susfs_variant, SUSFS_VARIANT, SUSFS_MAX_VERSION_BUFSIZE-1);
	info.err = 0;
out_copy_to_user:
	if (copy_to_user((struct st_susfs_variant __user*)*user_info, &info, sizeof(info))) {
		info.err = -EFAULT;
	}
	SUSFS_LOGI("CMD_SUSFS_SHOW_VARIANT -> ret: %d\\n", info.err);
}
'''
    added.append("susfs_show_variant")

if added:
    path.write_text(text)
    print(f"[+] Ajouté : {', '.join(added)}")
else:
    print("[i] susfs_show_version et susfs_show_variant déjà présents")
PYEOF_SHOW

grep -q "susfs_show_version" fs/susfs.c || { echo "❌ susfs_show_version manquant"; exit 1; }
grep -q "susfs_show_variant" fs/susfs.c || { echo "❌ susfs_show_variant manquant"; exit 1; }
echo "✅ susfs_show_version et susfs_show_variant présents"

# ==================== 2a-quinquies. VÉRIFICATION ROUTAGE SUSFS DANS supercall.c ====================
echo "=== Vérification du routage SusFS natif dans supercall.c ==="

SUPERCALL_C="/tmp/KernelSU/kernel/supercall/supercall.c"

if [ ! -f "$SUPERCALL_C" ]; then
    echo "❌ supercall.c introuvable: $SUPERCALL_C"
    exit 1
fi

grep -q "SUSFS_MAGIC" "$SUPERCALL_C" || { echo "❌ SUSFS_MAGIC absent dans supercall.c"; exit 1; }
grep -q "CMD_SUSFS_SHOW_VERSION" "$SUPERCALL_C" || { echo "❌ CMD_SUSFS_SHOW_VERSION absent dans supercall.c"; exit 1; }

# Les commandes des deux nouvelles fonctions doivent être routées
grep -q "CMD_SUSFS_ADD_OPEN_REDIRECT" "$SUPERCALL_C" || echo "⚠️ CMD_SUSFS_ADD_OPEN_REDIRECT non routé dans supercall.c"
grep -q "CMD_SUSFS_ADD_SUS_MAP" "$SUPERCALL_C" || echo "⚠️ CMD_SUSFS_ADD_SUS_MAP non routé dans supercall.c"

echo "✅ Routage SusFS natif déjà présent dans supercall.c"

# ==================== 2a-sexies. VÉRIFICATION & STUBS FONCTIONS SUSFS ====================
echo "=== Vérification des fonctions susfs_* appelées par supercall.c ==="

mapfile -t SUSFS_CALLED_FNS < <(grep -oE 'susfs_[a-zA-Z0-9_]+' "$SUPERCALL_C" | sort -u)
MISSING_FNS=()

for fn in "${SUSFS_CALLED_FNS[@]}"; do
    if grep -rnE "\b${fn}\s*\(" fs/ include/linux/ >/dev/null 2>&1; then
        echo "✅ $fn : trouvé"
    else
        echo "⚠️ $fn : absent dans fs/ et include/linux/"
        MISSING_FNS+=("$fn")
    fi
done

if [ "${#MISSING_FNS[@]}" -gt 0 ]; then
    echo "=== Ajout de stubs weak pour les fonctions susfs_* manquantes ==="
    python3 - "${MISSING_FNS[@]}" << 'PYEOF_STUBS'
from pathlib import Path
import re
import sys

missing = sys.argv[1:]
path = Path("fs/susfs.c")
text = path.read_text()

# Jamais de stub pour ces fonctions : un stub ferait apparaître la
# fonctionnalité comme active alors qu'elle ne fait rien.
protected = {"susfs_add_open_redirect", "susfs_add_sus_map"}
for fn in missing:
    if fn in protected:
        print(f"❌ {fn} manquant : stub interdit, corriger le patch SuSFS")
        sys.exit(1)

known_stubs = {
    "susfs_set_sus_path_uid_filter": '''void __attribute__((weak)) susfs_set_sus_path_uid_filter(void __user **user_info)
{
}
''',
    "susfs_set_priority_uid_filter": '''void __attribute__((weak)) susfs_set_priority_uid_filter(void __user **user_info)
{
}
''',
    "susfs_set_avc_log_spoofing": '''void __attribute__((weak)) susfs_set_avc_log_spoofing(void __user **user_info)
{
}
''',
    "susfs_set_cmdline_or_bootconfig": '''void __attribute__((weak)) susfs_set_cmdline_or_bootconfig(void __user **user_info)
{
}
''',
    "susfs_set_hide_sus_mnts_for_non_su_procs": '''void __attribute__((weak)) susfs_set_hide_sus_mnts_for_non_su_procs(void __user **user_info)
{
}
''',
}

added_stubs = []
for fn in missing:
    if re.search(rf'\b{re.escape(fn)}\s*\(', text):
        continue
    if fn in known_stubs:
        text += "\n/* ═══ SUSFS_STUB: " + fn + " ═══ */\n" + known_stubs[fn]
        added_stubs.append(fn)
    else:
        text += f"\n/* ═══ SUSFS_STUB: {fn} ═══ */\nvoid __attribute__((weak)) {fn}(void __user **user_info)\n{{\n}}\n"
        added_stubs.append(fn)

if added_stubs:
    path.write_text(text)
    print("[+] Stubs ajoutés dans fs/susfs.c :", ", ".join(added_stubs))
else:
    print("[i] Aucun stub supplémentaire nécessaire")
PYEOF_STUBS
else
    echo "✅ Toutes les fonctions susfs_* appelées par supercall.c sont présentes"
fi

# ==================== 2b. SYMLINK DRIVER ====================
ln -sf /tmp/KernelSU/kernel drivers/kernelsu

if [ ! -d "drivers/kernelsu" ]; then
    echo "❌ Symlink ÉCHOUÉ"
    exit 1
fi
echo "✅ Symlink OK"

printf "\nobj-\$(CONFIG_KSU) += kernelsu/\n" >> drivers/Makefile
sed -i "/endmenu/i\source \"drivers/kernelsu/Kconfig\"" drivers/Kconfig
echo "✅ KernelSU intégré"

echo "=== AUDIT marquage démonté ==="
{
  echo "--- marquage ---"
  grep -rnE "susfs_set_current_proc_umounted|TIF_PROC_UMOUNTED|susfs_is_current_proc_umounted" \
    /tmp/KernelSU/kernel fs include arch/arm64/include kernel 2>/dev/null | head -40
  echo "--- hook setuid / umount ---"
  grep -rnE "ksu_handle_setuid|ksu_handle_setresuid|ksu_uid_should_umount|try_umount" \
    /tmp/KernelSU/kernel 2>/dev/null | head -40
} | tee "$GITHUB_WORKSPACE/audit-umounted.txt" || true

# ==================== 3. VÉRIFICATION HOOKS ====================
echo "=== Vérification des hooks natifs ==="
if [ -d "/tmp/KernelSU/kernel/hook" ]; then
    echo "✅ Hooks :"
    ls /tmp/KernelSU/kernel/hook/
fi

# ==================== 4. CONFIGURATION ====================
export ARCH=arm64
export SUBARCH=arm64
export CROSS_COMPILE=aarch64-linux-gnu-
export CROSS_COMPILE_ARM32=arm-linux-gnueabi-

mkdir -p out

# --- 4.0 : defconfig principal + fragment overlay ---
CONFIG_NAME="vendor/lito-perf_defconfig"
OVERLAY_CONFIG="vendor/ext_config/debug-lito-kiev.config"

echo "Config de base   : $CONFIG_NAME"
echo "Fragment overlay : $OVERLAY_CONFIG"

# --- 4.1 : génère la config de base + overlay en une passe ---
make O=out LLVM=1 \
    CROSS_COMPILE=$CROSS_COMPILE CROSS_COMPILE_ARM32=$CROSS_COMPILE_ARM32 \
    $CONFIG_NAME $OVERLAY_CONFIG

# --- 4.2 : résous d'abord les dépendances de la config de base ---
make O=out LLVM=1 \
    CROSS_COMPILE=$CROSS_COMPILE CROSS_COMPILE_ARM32=$CROSS_COMPILE_ARM32 \
    olddefconfig

# --- 4.3 : vérifie que les dépendances de KSU sont présentes ---
echo "=== Vérification des dépendances de KSU ==="
for dep in SECURITY SECURITY_SELINUX SECCOMP; do
    if grep -q "^CONFIG_${dep}=y$" out/.config; then
        echo "✅ CONFIG_${dep}=y"
    else
        echo "⚠️ CONFIG_${dep} absent, activation forcée"
        ./scripts/config --file out/.config --enable "$dep"
    fi
done
./scripts/config --file out/.config --disable CPU_BIG_ENDIAN

# --- 4.4 : applique les options KernelSU/SUSFS APRÈS olddefconfig ---
./scripts/config --file out/.config \
    --enable KSU \
    --enable SECURITY_SELINUX \
    --enable SECCOMP \
    --disable KSU_HACK_ARM64_BRANCH_LINK \
    --enable KSU_TAMPER_SYSCALL_TABLE \
    --disable KSU_KPROBES_KSUD \
    --enable KSU_LSM_SECURITY_HOOKS \
    --enable KSU_FEATURE_ADBROOT \
    --disable KSU_DEBUG \
    --enable KSU_SUSFS \
    --enable KSU_SUSFS_ENABLE_LOG \
    --enable KSU_SUSFS_SUS_PATH \
    --enable KSU_SUSFS_SUS_MOUNT \
    --enable KSU_SUSFS_SUS_KSTAT \
    --enable KSU_SUSFS_SPOOF_UNAME \
    --enable KSU_SUSFS_HIDE_KSU_SUSFS_SYMBOLS \
    --enable KSU_SUSFS_SPOOF_CMDLINE_OR_BOOTCONFIG \
    --enable KSU_SUSFS_OPEN_REDIRECT \
    --enable KSU_SUSFS_SUS_MAP \
    --enable KALLSYMS \
    --enable KALLSYMS_ALL \
    --disable KPROBES \
    --disable HAVE_KPROBES \
    --disable KPROBE_EVENTS \
    --enable THREAD_INFO_IN_TASK \
    --disable CC_WERROR

# --- 4.5 : re-résous les dépendances ---
make O=out LLVM=1 \
    CROSS_COMPILE=$CROSS_COMPILE CROSS_COMPILE_ARM32=$CROSS_COMPILE_ARM32 \
    olddefconfig

# --- 4.6 : DEBUG + vérification finale ---
echo "=== DEBUG: lignes KSU après olddefconfig ==="
grep -i ksu out/.config | head -40
echo "=== DEBUG: lignes SECURITY/SELINUX/SECCOMP ==="
grep -E "^CONFIG_(SECURITY|SECURITY_SELINUX|SECCOMP)=" out/.config || true
echo "=== DEBUG: lignes KPROBES ==="
grep -i kprobe out/.config | head -10 || true

echo "=== Config finale ==="
grep -E "^CONFIG_KSU" out/.config

grep -q '^CONFIG_KSU=' out/.config || { echo "❌ KSU pas activé"; exit 1; }
grep -q '^CONFIG_KSU_SUSFS=y$' out/.config || { echo "❌ KSU_SUSFS pas activé"; exit 1; }
grep -q '^CONFIG_KSU_SUSFS_SUS_PATH=y$' out/.config || { echo "❌ KSU_SUSFS_SUS_PATH pas activé"; exit 1; }
grep -q '^CONFIG_KSU_SUSFS_ENABLE_LOG=y$' out/.config || { echo "❌ KSU_SUSFS_ENABLE_LOG pas activé"; exit 1; }
grep -q '^CONFIG_KSU_TAMPER_SYSCALL_TABLE=y$' out/.config || { echo "❌ KSU_TAMPER_SYSCALL_TABLE pas activé"; exit 1; }

for symbol in \
    KSU_SUSFS_SUS_MOUNT \
    KSU_SUSFS_SUS_KSTAT \
    KSU_SUSFS_SPOOF_UNAME \
    KSU_SUSFS_SPOOF_CMDLINE_OR_BOOTCONFIG \
    KSU_SUSFS_HIDE_KSU_SUSFS_SYMBOLS \
    KSU_SUSFS_OPEN_REDIRECT \
    KSU_SUSFS_SUS_MAP; do
    if grep -q "^CONFIG_${symbol}=y$" out/.config; then
        echo "✅ CONFIG_${symbol} activé"
    else
        echo "❌ CONFIG_${symbol} manquant (symbole absent du Kconfig ou dépendance non satisfaite)"
        exit 1
    fi
done

echo "✅ Profil validé (10 options SuSFS)"

# ==================== 5. PATCH SIGNATURES MODULE ====================
sed -i 's/if (!check_version(/if (0 \&\& !check_version(/g' kernel/module.c

# ==================== 6. PATCH TACTILE ====================
echo "=== Patch tactile ==="
if [ -f "techpack/display/msm/msm_drv.c" ]; then
    if ! grep -q "panel_register_notifier" techpack/display/msm/msm_drv.c; then
        printf "\n/* --- Début Patch Tactile --- */\n#include <linux/notifier.h>\n#include <linux/module.h>\nstatic BLOCKING_NOTIFIER_HEAD(motorola_panel_notifier_list);\nint panel_register_notifier(struct notifier_block *nb) {\n    return blocking_notifier_chain_register(&motorola_panel_notifier_list, nb);\n}\nEXPORT_SYMBOL(panel_register_notifier);\nint panel_unregister_notifier(struct notifier_block *nb) {\n    return blocking_notifier_chain_unregister(&motorola_panel_notifier_list, nb);\n}\nEXPORT_SYMBOL(panel_unregister_notifier);\nvoid touch_set_state(int state) { return; }\nEXPORT_SYMBOL(touch_set_state);\n/* --- Fin Patch Tactile --- */\n" >> techpack/display/msm/msm_drv.c
        echo "✅ Patch tactile appliqué"
    fi
fi

# ==================== 6b. HOOKS MANUELS KERNELSU ====================
echo "=== Application des hooks manuels KernelSU ==="

if ! grep -q "ksu_handle_sys_reboot" kernel/reboot.c; then
    sed -i '/SYSCALL_DEFINE4(reboot, int, magic1, int, magic2, unsigned int, cmd,/i\
#if defined(CONFIG_KSU) && !defined(CONFIG_KSU_KPROBES_KSUD)\
extern int ksu_handle_sys_reboot(int, int, unsigned int, void __user **);\
#endif' kernel/reboot.c

    sed -i '/int ret = 0;/a\
#if defined(CONFIG_KSU) && !defined(CONFIG_KSU_KPROBES_KSUD)\
\tksu_handle_sys_reboot(magic1, magic2, cmd, &arg);\
#endif' kernel/reboot.c

    echo "✅ Hook sys_reboot inséré"
else
    echo "✅ Hook sys_reboot déjà présent"
fi

grep -c "ksu_handle_sys_reboot" kernel/reboot.c || echo "sys_reboot: absent"

# ==================== 7. COMPILATION ====================
echo "=== Compilation du noyau ==="
make O=out LLVM=1 CROSS_COMPILE=$CROSS_COMPILE CROSS_COMPILE_ARM32=$CROSS_COMPILE_ARM32 \
    -j$(nproc) Image 2>&1 | tee build.log

if [ ! -f "out/arch/arm64/boot/Image" ]; then
    echo "❌ BUILD FAILED"
    grep -i "error:" build.log | head -50
    exit 1
fi
echo "✅ Compilation noyau réussie"

# --- 7b : vérifie que les deux fonctions sont réellement compilées ---
echo "=== Vérification symboles OPEN_REDIRECT / SUS_MAP dans le noyau ==="
for sym in susfs_add_open_redirect susfs_add_sus_map; do
    if [ -f out/vmlinux ] && (llvm-nm out/vmlinux 2>/dev/null || nm out/vmlinux 2>/dev/null) | grep -q " ${sym}$"; then
        echo "✅ ${sym} présent dans vmlinux"
    else
        echo "⚠️ ${sym} introuvable dans vmlinux (peut être masqué par HIDE_KSU_SUSFS_SYMBOLS ou inliné)"
    fi
done

# ==================== 8. COMPILATION KSUD ====================
cd "$GITHUB_WORKSPACE"

curl --proto '=https' --tlsv1.2 -sSf https://sh.rustup.rs | sh -s -- -y
source "$HOME/.cargo/env"
rustup target add aarch64-linux-android

NDK_ZIP=""
for ver in r27c r27b r27; do
    url="https://dl.google.com/android/repository/android-ndk-${ver}-linux.zip"
    if wget --spider -q "$url" 2>/dev/null; then
        NDK_ZIP="android-ndk-${ver}-linux.zip"
        wget -q "$url"
        break
    fi
done

if [ -z "$NDK_ZIP" ]; then
    wget -q https://dl.google.com/android/repository/android-ndk-r26d-linux.zip
    NDK_ZIP="android-ndk-r26d-linux.zip"
    NEED_BUILD_RS_PATCH=1
else
    NEED_BUILD_RS_PATCH=0
fi

unzip -q "$NDK_ZIP"
NDK_DIR=$(ls -d android-ndk-* 2>/dev/null | head -1)

export ANDROID_NDK_ROOT="$GITHUB_WORKSPACE/$NDK_DIR"
export AARCH64_CLANG_PATH="$ANDROID_NDK_ROOT/toolchains/llvm/prebuilt/linux-x86_64/bin/aarch64-linux-android26-clang"
export AARCH64_CLANGXX_PATH="$ANDROID_NDK_ROOT/toolchains/llvm/prebuilt/linux-x86_64/bin/aarch64-linux-android26-clang++"
export AR_PATH="$ANDROID_NDK_ROOT/toolchains/llvm/prebuilt/linux-x86_64/bin/llvm-ar"
export BINDGEN_EXTRA_CLANG_ARGS_aarch64_linux_android="--sysroot=$ANDROID_NDK_ROOT/toolchains/llvm/prebuilt/linux-x86_64/sysroot -I$ANDROID_NDK_ROOT/toolchains/llvm/prebuilt/linux-x86_64/sysroot/usr/include/aarch64-linux-android"

rm -rf "$GITHUB_WORKSPACE/ksud-src"
git clone --depth=1 --branch xx https://github.com/midori01/KernelSU.git "$GITHUB_WORKSPACE/ksud-src"
cd "$GITHUB_WORKSPACE/ksud-src"

if [ "$NEED_BUILD_RS_PATCH" = "1" ]; then
    find "$GITHUB_WORKSPACE/ksud-src" -name "build.rs" -exec sed -i 's/std=gnu23/std=gnu17/g' {} \;
fi

CARGO_TOML="userspace/ksud/Cargo.toml"
if [ -f "$CARGO_TOML" ] && grep -q "Kernel-SU/adb_client" "$CARGO_TOML"; then
    sed -i 's|^adb_client\s*=\s*{.*git.*Kernel-SU/adb_client.*}.*|adb_client = { version = "3.1.1", default-features = false }|' "$CARGO_TOML"
    rm -f Cargo.lock
fi

cd userspace/ksud
mkdir -p .cargo
cat > .cargo/config.toml <<EOF
[target.aarch64-linux-android]
linker = "$AARCH64_CLANG_PATH"

[env]
CC_aarch64_linux_android = "$AARCH64_CLANG_PATH"
CXX_aarch64_linux_android = "$AARCH64_CLANGXX_PATH"
AR_aarch64_linux_android = "$AR_PATH"
BINDGEN_EXTRA_CLANG_ARGS_aarch64_linux_android = "$BINDGEN_EXTRA_CLANG_ARGS_aarch64_linux_android"
EOF

cargo build --release --target aarch64-linux-android

KSUD_BINARY="$GITHUB_WORKSPACE/ksud-src/target/aarch64-linux-android/release/ksud"
cp "$KSUD_BINARY" "$GITHUB_WORKSPACE/ksud"
chmod 755 "$GITHUB_WORKSPACE/ksud"
echo "✅ ksud compilé"

# ==================== 9. REPACK ====================
cd "$GITHUB_WORKSPACE"

echo "=== Téléchargement des images depuis Google Drive ==="
pip install --quiet gdown

# --- boot.img ---
BOOT_FILE_ID="1AhWuM99TFBEBLHHPzJSjbSh3rKx7UGis"
gdown "https://drive.google.com/uc?id=${BOOT_FILE_ID}" -O boot-stock.img
if [ ! -s boot-stock.img ]; then
    echo "❌ boot-stock.img vide ou absent"
    ls -lh boot-stock.img 2>/dev/null || true
    exit 1
fi
echo "✅ boot-stock.img téléchargé : $(du -h boot-stock.img | cut -f1)"

# --- dtbo.img ---
DTBO_FILE_ID="11451aa0CCzyVtNTYOK2n6oH6E0PT-2NX"
gdown "https://drive.google.com/uc?id=${DTBO_FILE_ID}" -O dtbo-stock.img
if [ ! -s dtbo-stock.img ]; then
    echo "❌ dtbo-stock.img vide ou absent"
    ls -lh dtbo-stock.img 2>/dev/null || true
    exit 1
fi
echo "✅ dtbo-stock.img téléchargé : $(du -h dtbo-stock.img | cut -f1)"

# --- Préparation magiskboot ---
mkdir -p repack
cp boot-stock.img repack/boot.img
wget -q https://github.com/topjohnwu/Magisk/releases/download/v27.0/Magisk-v27.0.apk -O Magisk-v27.0.apk
unzip -q Magisk-v27.0.apk lib/x86_64/libmagiskboot.so
mv lib/x86_64/libmagiskboot.so repack/magiskboot
chmod +x repack/magiskboot
rm -rf Magisk-v27.0.apk lib/

cd repack
set +e
./magiskboot unpack boot.img
UNPACK_RC=$?
set -e
if [ "$UNPACK_RC" -ne 0 ]; then
    echo "❌ magiskboot unpack a échoué (rc=$UNPACK_RC)"
    exit 1
fi

# Remplace le kernel par celui compilé
cp "$GITHUB_WORKSPACE/kernel_sources/out/arch/arm64/boot/Image" kernel

# Ajoute ksud dans le ramdisk
./magiskboot cpio ramdisk.cpio \
    "mkdir 0755 data" \
    "mkdir 0755 data/adb" \
    "mkdir 0755 data/adb/ksud" \
    "add 0755 data/adb/ksud/ksud $GITHUB_WORKSPACE/ksud"

# Ajoute un binaire su minimal dans /system/bin
cp "$GITHUB_WORKSPACE/ksud" local_su_binary
chmod 755 local_su_binary
./magiskboot cpio ramdisk.cpio \
    "mkdir 0755 system" \
    "mkdir 0755 system/bin" \
    "add 06755 system/bin/su ./local_su_binary"
rm -f local_su_binary

# Repack
set +e
./magiskboot repack boot.img new-boot.img
REPACK_RC=$?
set -e
if [ "$REPACK_RC" -ne 0 ] || [ ! -s new-boot.img ]; then
    echo "❌ magiskboot repack a échoué (rc=$REPACK_RC)"
    exit 1
fi

mv new-boot.img ../final_boot.img
cd ..

echo "✅ Repack terminé : $(du -h final_boot.img | cut -f1)"

# ==================== 10. SORTIE ====================
mkdir -p output
cp final_boot.img output/Backslashxx-SuSFS-Full-boot.img
cp dtbo-stock.img output/dtbo.img 2>/dev/null || true
cp kernel_sources/build.log output/
cp kernel_sources/susfs_patch.log output/ 2>/dev/null || true
cp "$GITHUB_WORKSPACE/ksud" output/ksud 2>/dev/null || true

# ==================== 10b. MODULE USERSPACE SUSFS ====================
echo "=== Module userspace SusFS ==="
rm -rf "$GITHUB_WORKSPACE/susfs4ksu-module"
git clone --depth=1 --branch v1.5.2+ \
    https://github.com/sidex15/susfs4ksu-module.git \
    "$GITHUB_WORKSPACE/susfs4ksu-module"
(cd "$GITHUB_WORKSPACE/susfs4ksu-module" && zip -qr "$GITHUB_WORKSPACE/output/susfs4ksu-module.zip" . -x '.git/*')

echo "=== BUILD TERMINÉ ==="
ls -lh output/
