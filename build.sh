#!/bin/bash
# =============================================================================
# BUILD : LineageOS 23.2 (Android 16 QPR2) + KernelSU (base backslashxx) + SusFS
# Appareil : Motorola One 5G Ace (kiev / lito)
# Kernel   : 4.19.325
# Source   : LineageOS/android_kernel_motorola_sm8250 (branche lineage-23.2)
# KernelSU : kaixenberg/KernelSU, commit 372948b9 (fork, base backslashxx)
# Hooks    : KSU_TAMPER_SYSCALL_TABLE + hooks manuels (sys_reboot)
# SusFS    : patch cyberc3dr nGKI 4.19 + routage direct dans supercall.c
# Profil   : SUS_PATH + core + logs + SUS_MOUNT + SUS_KSTAT + TRY_UMOUNT +
#            SPOOF_UNAME + HIDE_KSU_SUSFS_SYMBOLS + SPOOF_CMDLINE_OR_BOOTCONFIG
#
# CORRECTIONS (cherche "CORRECTION") :
#   C1  set -eo pipefail : un echec de make n'est plus masque par tee
#   C2  Etape 6b : hook sys_reboot insere UNIQUEMENT dans SYSCALL_DEFINE4(reboot)
#       + controle du nombre d'appels (l'ancien sed touchait chaque "int ret = 0;")
#   C3  Etape 9 : boot.img / dtbo.img via Google Drive (gdown) au lieu de
#       mirrorbits.lineageos.org (404 -> curl 22 -> exit 22). gdown installe
#       proprement malgre PEP 668, 3 tentatives, verification du magic.
#   C4  Etape 9 : magiskboot unpack fail-fast (plus de set +e)
#   C5  Etape 10 : dtbo.img copie sans masquer l'erreur
#
# INCHANGE : KSU_REPO / KSU_SHA + clone_ksu(), base lito-perf_defconfig + fragment
# =============================================================================
set -eo pipefail   # CORRECTION C1

# ==================== RAPPORT AUTOMATIQUE — une seule insertion ====================
rapport() {
  local rc=$?
  set +e +o pipefail
  local K="$GITHUB_WORKSPACE/kernel_sources"
  local O="$GITHUB_WORKSPACE/output"
  local R="$O/RAPPORT.txt"
  local D="$K/drivers/kernelsu"; [ -d "$D" ] || D="$K/KernelSU-Next/kernel"
  local SM; SM=$(ls "$O"/System.map-* 2>/dev/null | head -1)
  local IMG; IMG=$(ls "$O"/Image-* 2>/dev/null | head -1)
  local BOOT; BOOT=$(ls "$O"/*boot.img 2>/dev/null | head -1)
  local BL="$K/build.log"

  {
  echo "################ RAPPORT UNIQUE — ${VER:-?} ################"
  echo "exit_code=$rc  date=$(date -u +%FT%TZ)"

  echo ""; echo "== 1. DRIVER =="
  if [ -d "$K/KernelSU-Next/.git" ]; then
    echo "commit   : $(git -C "$K/KernelSU-Next" rev-parse HEAD 2>/dev/null)"
    echo "describe : $(git -C "$K/KernelSU-Next" describe --tags --always 2>/dev/null)"
    echo "branche  : $(git -C "$K/KernelSU-Next" rev-parse --abbrev-ref HEAD 2>/dev/null)"
  fi
  echo "UAPI     : $(sed -nE 's/.*KERNEL_SU_UAPI_VERSION[^0-9]*([0-9]+).*/\1/p' "$K/KernelSU-Next/uapi/supercall.h" 2>/dev/null | head -1)"
  grep -E "^-- KernelSU-Next (version|tag|Manager|Hook mode)" "$BL" 2>/dev/null | head -8

  echo ""; echo "== 2. SUSFS =="
  grep -m1 '^#define SUSFS_VERSION' "$K/include/linux/susfs.h" 2>/dev/null || echo "header absent"
  grep -E "^-- SUSFS_VERSION" "$BL" 2>/dev/null
  [ -f "$K/fs/susfs.c" ] && echo "fs/susfs.c : $(wc -l < "$K/fs/susfs.c") lignes"

  echo ""; echo "== 3. PATCH : rejets / fuzz / offsets =="
  echo "rejects restants : $(find "$O/rejects" -name '*.rej' 2>/dev/null | wc -l)"
  echo "rejects initiaux : $(find "$O/rejects-initiaux" -name '*.rej' 2>/dev/null | wc -l)"
  grep -nE "FAILED|fuzz|offset" "$O/susfs-apply.log" 2>/dev/null | head -20 || echo "  aucun"

  echo ""; echo "== 4. HOOKS MANUELS (insertion réelle dans la source) =="
  for f in fs/exec.c fs/open.c fs/read_write.c fs/stat.c kernel/reboot.c; do
    printf '  %-20s ksu_handle_ x%s\n' "$f" "$(grep -c 'ksu_handle_' "$K/$f" 2>/dev/null)"
  done
  grep -E "No hooks were defined|Hook mode" "$BL" 2>/dev/null | head -3

  echo ""; echo "== 5. CONFIG EFFECTIVE =="
  grep -E "^CONFIG_KSU|^# CONFIG_KSU" "$K/out/.config" 2>/dev/null || echo "  .config absent"

  echo ""; echo "== 6. SYMBOLES (System.map) =="
  if [ -n "$SM" ]; then
    echo "  susfs_=$(grep -c ' susfs_' "$SM")  ksu_=$(grep -c ' ksu_' "$SM")  susfs_glue=$(grep -c 'susfs_glue' "$SM")"
    for s in susfs_init susfs_add_sus_path susfs_add_sus_kstat susfs_set_uname susfs_add_sus_map \
             susfs_add_open_redirect susfs_set_avc_log_spoofing susfs_show_version \
             ksu_handle_sys_reboot ksu_handle_execveat ksu_handle_faccessat ksu_handle_stat \
             ksu_handle_sys_read ksu_vfs_read_hook path_umount; do
      printf '  %-34s %s\n' "$s" "$(grep -c " $s\$" "$SM")"
    done
  else echo "  System.map absent (build non terminé)"; fi

  echo ""; echo "== 7. SELINUX_HIDE : compilé ou orphelin ? =="
  if [ -d "$D" ]; then
    grep -c 'feature/selinux_hide.o' "$D/Kbuild" 2>/dev/null | sed 's/^/  dans Kbuild objs : /'
    [ -f "$D/feature/selinux_hide.c" ] && echo "  .c présent : $(wc -l < "$D/feature/selinux_hide.c") lignes" || echo "  .c ABSENT"
    grep -rl 'include.*selinux_hide\.c' "$D/" 2>/dev/null | head -3
  fi
  [ -n "$SM" ] && { grep -E ' (ksu_selinux_hide_init|ksu_selinux_hide_handle_post_fs_data)$' "$SM" || echo "  🚨 ABSENT du binaire → Duck Detector non corrigé"; }

  echo ""; echo "== 8. DISPATCH : commandes du module vs noyau =="
  echo "  (O=oui N=non ; def=N → version mismatch ; def=O use=N → IGNORE en silence)"
  printf '  %-38s %-5s %-5s %s\n' COMMANDE def use VERDICT
  for c in SHOW_VERSION SHOW_VARIANT SHOW_ENABLED_FEATURES ENABLE_LOG ENABLE_AVC_LOG_SPOOFING \
           SET_UNAME SET_CMDLINE_OR_BOOTCONFIG ADD_SUS_PATH ADD_SUS_PATH_LOOP \
           ADD_SUS_KSTAT ADD_SUS_KSTAT_STATICALLY UPDATE_SUS_KSTAT \
           HIDE_SUS_MNTS_FOR_NON_SU_PROCS HIDE_SUS_MNTS_FOR_ALL_PROCS \
           ADD_TRY_UMOUNT ADD_SUS_MOUNT ADD_SUS_MAP ADD_OPEN_REDIRECT \
           SET_SDCARD_ROOT_PATH SET_ANDROID_DATA_ROOT_PATH SET_PRIORITY_UID_FILTER; do
    sym="CMD_SUSFS_$c"
    grep -rwq "$sym" "$K/include/linux/susfs.h" 2>/dev/null && def=O || def=N
    grep -rwq "$sym" "$D/" 2>/dev/null && use=O || use=N
    if   [ "$def" = O ] && [ "$use" = O ]; then v="OK"
    elif [ "$def" = O ] && [ "$use" = N ]; then v="🚨 IGNORE"
    elif [ "$def" = N ] && [ "$use" = N ]; then v="absent (version)"
    else v="??"; fi
    printf '  %-38s %-5s %-5s %s\n' "$c" "$def" "$use" "$v"
  done

  echo ""; echo "== 9. OÙ LE FUZZ A ATTERRI (mm/memory.c) =="
  [ -f "$K/mm/memory.c" ] && python3 - "$K/mm/memory.c" <<'PY'
import re,sys
L=open(sys.argv[1],errors='replace').read().split('\n')
idx=[i for i,l in enumerate(L) if 'CONFIG_KSU_SUSFS' in l and 'ifdef' in l]
if not idx: print("  aucun bloc SuSFS")
for i in idx[:4]:
    j=i
    while j>0 and not re.match(r'^[A-Za-z_][\w \*]*\w\(', L[j]): j-=1
    print(f"  bloc l.{i+1} → fonction probable l.{j+1}: {L[j][:70]}")
PY

  echo ""; echo "== 10. BOOT.IMG =="
  ls -l "$GITHUB_WORKSPACE/boot-stock.img" "$BOOT" 2>/dev/null
  [ -n "$IMG" ] && echo "Image    : $(sha256sum "$IMG" | cut -d' ' -f1)"
  [ -f "$GITHUB_WORKSPACE/verify/kernel" ] && echo "extrait  : $(sha256sum "$GITHUB_WORKSPACE/verify/kernel" | cut -d' ' -f1)"

  echo ""; echo "== 11. DIFF NOYAU (stat) =="
  git -C "$K" diff --stat 2>/dev/null | tail -22

  echo ""; echo "== 12. ERREURS (si échec) =="
  head -20 "$O/build-errors.txt" 2>/dev/null || echo "  pas de build-errors.txt"

  echo ""; echo "################ FIN RAPPORT ################"
  } > "$R" 2>&1

  echo ""; echo "=================================================="
  echo "📄 RAPPORT À PARTAGER : output/RAPPORT.txt"
  echo "=================================================="
  cat "$R"
  return $rc
}
trap rapport EXIT
# ==================== FIN DU BLOC ====================

SCRIPT_DIR=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)

# Source du driver epinglee sur un commit precis.
# Ne pas remplacer par une branche : le depot d'origine reecrit son historique.
KSU_REPO="https://github.com/kaixenberg/KernelSU.git"
KSU_SHA="372948b9f65f02bead33f54b88a4b8322c3217b8"

clone_ksu() {
    # $1 = dossier de destination ; echoue si le commit est introuvable
    rm -rf "$1"
    git init -q "$1"
    git -C "$1" remote add origin "$KSU_REPO"
    git -C "$1" fetch --depth=1 origin "$KSU_SHA"
    git -C "$1" checkout -q FETCH_HEAD
}

echo "=== BUILD KernelSU (kaixenberg @ 372948b9, base backslashxx) + SusFS (routage supercall.c) ==="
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

# ==================== 2. CLONE KERNELSU ====================
echo "=== Clone KernelSU (kaixenberg @ $KSU_SHA) ==="
rm -rf drivers/kernelsu /tmp/KernelSU || true
clone_ksu /tmp/KernelSU
git -C /tmp/KernelSU log --oneline -1
echo "✅ Commit $KSU_SHA checkout"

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

# ==================== 2a-ter. DÉFINITIONS MANQUANTES SUSFS ====================
echo "=== Ajout des définitions manquantes SuSFS ==="
if [ ! -f "fs/susfs.c" ]; then
    echo "❌ fs/susfs.c introuvable"
    exit 1
fi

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

# ==================== 2a-quater. SHOW_VERSION + SHOW_VARIANT ====================
echo "=== Ajout de susfs_show_version et susfs_show_variant ==="
python3 << 'PYEOF_SHOW'
from pathlib import Path

path = Path("fs/susfs.c")
text = path.read_text()
added = []

if 'susfs_show_version' not in text:
    text += r'''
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
	SUSFS_LOGI("CMD_SUSFS_SHOW_VERSION -> ret: %d\n", info.err);
}
'''
    added.append("susfs_show_version")

if 'susfs_show_variant' not in text:
    text += r'''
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
	SUSFS_LOGI("CMD_SUSFS_SHOW_VARIANT -> ret: %d\n", info.err);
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

# ==================== 2a-quinquies. ROUTAGE SUSFS DANS supercall.c ====================
echo "=== Ajout du routage SusFS dans supercall.c (méthode directe) ==="
SUPERCALL_C="/tmp/KernelSU/kernel/supercall/supercall.c"
if [ ! -f "$SUPERCALL_C" ]; then
    echo "❌ supercall.c introuvable: $SUPERCALL_C"
    exit 1
fi

python3 << 'PYEOF_SUPERCALL'
from pathlib import Path
import re

path = Path("/tmp/KernelSU/kernel/supercall/supercall.c")
text = path.read_text()
original = text
added = []

# ═══ 1. AJOUTER LES INCLUDES SUSFS ═══
if '#include <linux/susfs_def.h>' not in text:
    match = re.search(r'(#include\s+[^\n]+\n)', text)
    if match:
        includes_block = '''
#ifdef CONFIG_KSU_SUSFS
#include <linux/susfs.h>
#include <linux/susfs_def.h>
#endif
'''
        text = text[:match.end(1)] + includes_block + text[match.end(1):]
        added.append("includes SusFS")
        print("[+] Includes SusFS ajoutés")


# ═══ 3. GÉNÉRER LE ROUTAGE COMPLET DEPUIS LES HEADERS ═══
hdr = Path("include/linux/susfs.h").read_text()
dfd = Path("include/linux/susfs_def.h").read_text()
funcs = set(re.findall(r'\b(susfs_[a-z0-9_]+)\s*\(', hdr))
cmds = re.findall(r'^[ \t]*#define[ \t]+(CMD_SUSFS_[A-Z0-9_]+)[ \t]', dfd, re.M)
if not cmds:   # au cas où ce soit un enum
    cmds = list(dict.fromkeys(re.findall(r'\b(CMD_SUSFS_[A-Z0-9_]+)\b\s*[=,]', dfd)))
exc = {'SHOW_ENABLED_FEATURES': 'susfs_get_enabled_features',
       'ADD_SUS_KSTAT_STATICALLY': 'susfs_add_sus_kstat'}
cases, skipped = [], []
for c in cmds:
    suf = c[len('CMD_SUSFS_'):]
    cands = [exc[suf]] if suf in exc else [
        'susfs_' + suf.lower(), 'susfs_set_' + suf.lower(),
        'susfs_get_' + suf.lower(), 'susfs_add_' + suf.lower()]
    fn = next((f for f in cands if f in funcs), None)
    if fn:
        cases.append(f"\t\tcase {c}:\n\t\t\t{fn}(arg);\n\t\t\treturn 0;")
    else:
        skipped.append(c)
print(f"[i] {len(cases)} commandes routees / {len(cmds)} definies")
print(f"[i] sans fonction trouvee : {skipped}")
if len(cases) < 10:
    raise SystemExit("❌ routage incomplet : headers inattendus, ne pas continuer")

susfs_routing = (
 "\n#ifdef CONFIG_KSU_SUSFS\n"
 "\t/* SUSFS_ROUTING_C — routage genere depuis susfs.h / susfs_def.h */\n"
 "\tif (magic2 == 0xFAFAFAFA) {\n"
 "\t\tswitch (cmd) {\n"
 + "\n".join(cases) + "\n"
 "\t\tdefault:\n"
 "\t\t\tpr_info(\"susfs: commande NON routee 0x%x\\n\", cmd);\n"
 "\t\t\tbreak;\n"
 "\t\t}\n"
 "\t\treturn 0;\n"
 "\t}\n#endif\n"
)

pattern = r'(\s*)toolkit_handle_sys_reboot\(magic1, magic2, cmd, arg\);'
match = re.search(pattern, text)
if match:
    indent = match.group(1)
    text = text[:match.start()] + susfs_routing + '\n' + indent + 'toolkit_handle_sys_reboot(magic1, magic2, cmd, arg);' + text[match.end():]
    added.append("routage SusFS dans supercall.c")
    print("[+] Routage inséré AVANT toolkit_handle_sys_reboot")
else:
    print("[!] Pattern toolkit_handle_sys_reboot non trouvé")

if text != original:
    path.write_text(text)
    print(f"[+] Modifications : {', '.join(added)}")
else:
    print("[!] AUCUNE MODIFICATION")

print("")
print("=== DEBUG supercall.c ===")
if 'SUSFS_ROUTING_C' in text:
    print("✅ SUSFS_ROUTING_C présent")
if 'CMD_SUSFS_SHOW_VERSION' in text:
    print("✅ CMD_SUSFS_SHOW_VERSION présent")
PYEOF_SUPERCALL

if grep -q "SUSFS_ROUTING_C" "$SUPERCALL_C"; then
    echo "✅ Routage SusFS ajouté dans supercall.c"
else
    echo "❌ Échec du routage dans supercall.c"
    exit 1
fi

if grep -q "CMD_SUSFS_SHOW_VERSION" "$SUPERCALL_C"; then
    echo "✅ Constantes SusFS présentes"
else
    echo "❌ Constantes SusFS manquantes"
    exit 1
fi

set +e
echo ""
echo "═══════════════════════════════════════════════════════════════"
echo "=== VÉRIFICATION FINALE supercall.c ==="
echo "═══════════════════════════════════════════════════════════════"
echo ""
echo "=== 1. Routage SUSFS_ROUTING_C présent ? ==="
grep -n "SUSFS_ROUTING_C" "$SUPERCALL_C" 2>/dev/null
echo ""
echo "=== 2. Constantes SusFS définies ? ==="
grep -n "CMD_SUSFS_SHOW_VERSION\|CMD_SUSFS_ADD_SUS_PATH" "$SUPERCALL_C" 2>/dev/null | head -10
echo ""
echo "=== 3. Contenu de ksu_handle_sys_reboot (30 lignes) ==="
grep -n -A30 "int ksu_handle_sys_reboot" "$SUPERCALL_C" 2>/dev/null | head -40
echo ""
echo "═══════════════════════════════════════════════════════════════"
set -e

# ==================== 2a-sexies. ROUTAGE SUSFS COMPLET (généré) ====================
echo "=== Génération du routage SusFS complet depuis les headers ==="
python3 << 'PYEOF_GEN'
import re, sys
from pathlib import Path

sc  = Path("/tmp/KernelSU/kernel/supercall/supercall.c")
text = sc.read_text()
hdr = Path("include/linux/susfs.h").read_text()
dfd = Path("include/linux/susfs_def.h").read_text()
both = hdr + "\n" + dfd

funcs = set(re.findall(r'^\s*(?:extern\s+)?(?:void|int|bool|long|u32|ssize_t)\s+(susfs_[a-z0-9_]+)\s*\(', both, re.M))
if len(funcs) < 10:
    funcs = set(re.findall(r'\b(susfs_[a-z0-9_]+)\s*\(', both))

cmds = re.findall(r'^[ \t]*#define[ \t]+(CMD_SUSFS_[A-Z0-9_]+)[ \t]', dfd, re.M)
if not cmds:
    cmds = re.findall(r'\b(CMD_SUSFS_[A-Z0-9_]+)\b\s*[=,]', dfd)
cmds = list(dict.fromkeys(cmds))
print(f"[i] {len(cmds)} CMD_SUSFS_* definies / {len(funcs)} fonctions susfs_*")

exc = {'SHOW_ENABLED_FEATURES': 'susfs_get_enabled_features',
       'ADD_SUS_KSTAT_STATICALLY': 'susfs_add_sus_kstat'}
guard = {
 'ADD_SUS_PATH':'CONFIG_KSU_SUSFS_SUS_PATH',
 'ADD_SUS_PATH_LOOP':'CONFIG_KSU_SUSFS_SUS_PATH',
 'SET_SDCARD_ROOT_PATH':'CONFIG_KSU_SUSFS_SUS_PATH',
 'SET_ANDROID_DATA_ROOT_PATH':'CONFIG_KSU_SUSFS_SUS_PATH',
 'HIDE_SUS_MNTS_FOR_ALL_PROCS':'CONFIG_KSU_SUSFS_SUS_MOUNT',
 'HIDE_SUS_MNTS_FOR_NON_SU_PROCS':'CONFIG_KSU_SUSFS_SUS_MOUNT',
 'ADD_SUS_MOUNT':'CONFIG_KSU_SUSFS_SUS_MOUNT',
 'ADD_SUS_KSTAT':'CONFIG_KSU_SUSFS_SUS_KSTAT',
 'ADD_SUS_KSTAT_STATICALLY':'CONFIG_KSU_SUSFS_SUS_KSTAT',
 'UPDATE_SUS_KSTAT':'CONFIG_KSU_SUSFS_SUS_KSTAT',
 'SET_UNAME':'CONFIG_KSU_SUSFS_SPOOF_UNAME',
 'SET_CMDLINE_OR_BOOTCONFIG':'CONFIG_KSU_SUSFS_SPOOF_CMDLINE_OR_BOOTCONFIG',
 'ADD_TRY_UMOUNT':'CONFIG_KSU_SUSFS_TRY_UMOUNT',
 'ADD_SUS_MAP':'CONFIG_KSU_SUSFS_SUS_MAP',
 'ADD_OPEN_REDIRECT':'CONFIG_KSU_SUSFS_OPEN_REDIRECT',
}

cases, skipped = [], []
for c in cmds:
    suf = c[len('CMD_SUSFS_'):]
    cands = [exc[suf]] if suf in exc else [
        'susfs_' + suf.lower(), 'susfs_set_' + suf.lower(),
        'susfs_get_' + suf.lower(), 'susfs_add_' + suf.lower()]
    fn = next((f for f in cands if f in funcs), None)
    if not fn:
        skipped.append(suf); continue
    body = f"\t\tcase {c}:\n\t\t\t{fn}(arg);\n\t\t\treturn 0;"
    g = guard.get(suf)
    if g:
        body = f"#ifdef {g}\n{body}\n#endif"
    cases.append(body)

print(f"[i] {len(cases)} commandes routables")
print(f"[i] sans fonction trouvee : {skipped}")
if len(cases) < 10:
    sys.exit("❌ moins de 10 commandes routables : headers inattendus, arret")

# 1) supprimer les constantes devinées (fallback 0x555...)
text = re.sub(r'#ifndef (CMD_SUSFS_[A-Z0-9_]+)\n#define \1 0x[0-9a-fA-F]+\n#endif\n', '', text)

# 2) remplacer le switch existant par le switch généré
if 'switch (cmd) {' not in text:
    sys.exit("❌ switch (cmd) introuvable dans supercall.c")
start = text.index('switch (cmd) {')
i = text.index('{', start)
depth, j = 0, i
while j < len(text):
    if text[j] == '{': depth += 1
    elif text[j] == '}':
        depth -= 1
        if depth == 0: break
    j += 1
if depth != 0:
    sys.exit("❌ accolades du switch non equilibrees")

new = ('switch (cmd) {\n' + '\n'.join(cases) +
       '\n\t\tdefault:\n\t\t\tpr_info("susfs: commande NON routee 0x%x\\n", cmd);\n\t\t\tbreak;\n\t\t}')
sc.write_text(text[:i] + new + text[j+1:])
print(f"[+] switch remplace : {len(cases)} cas")
PYEOF_GEN

NB_CASES=$(grep -c "case CMD_SUSFS_" /tmp/KernelSU/kernel/supercall/supercall.c || true)
echo "Cas CMD_SUSFS_ dans supercall.c : $NB_CASES"
if [ "$NB_CASES" -lt 10 ]; then
    echo "❌ routage incomplet ($NB_CASES cas)"
    exit 1
fi
echo "✅ Routage SusFS complet en place"

# ==================== 2b. SYMLINK DRIVER ====================
ln -sf /tmp/KernelSU/kernel drivers/kernelsu
if [ ! -d "drivers/kernelsu" ]; then
    echo "❌ Symlink ÉCHOUÉ"
    exit 1
fi
echo "✅ Symlink OK"

python3 - <<'PYEOF_KCONFIG'
from pathlib import Path

path = Path("/tmp/KernelSU/kernel/Kconfig")
text = path.read_text()
marker = "\nconfig KSU_SUSFS\n"

if marker not in text:
    block = r'''
config KSU_SUSFS
	bool "SUSFS core (nGKI 4.19)"
	depends on KSU
	default n

config KSU_SUSFS_ENABLE_LOG
	bool "SUSFS logging"
	depends on KSU_SUSFS
	default n

config KSU_SUSFS_SUS_PATH
	bool "SUSFS path hiding"
	depends on KSU_SUSFS
	default n

config KSU_SUSFS_SUS_MOUNT
	bool "SUSFS mount hiding"
	depends on KSU_SUSFS
	default n

config KSU_SUSFS_SUS_KSTAT
	bool "SUSFS kstat hiding"
	depends on KSU_SUSFS
	default n

config KSU_SUSFS_SPOOF_UNAME
	bool "SUSFS uname spoofing"
	depends on KSU_SUSFS
	default n

config KSU_SUSFS_TRY_UMOUNT
	bool "SUSFS try umount"
	depends on KSU_SUSFS
	default n

config KSU_SUSFS_HIDE_KSU_SUSFS_SYMBOLS
	bool "SUSFS hide symbols"
	depends on KSU_SUSFS
	default n

config KSU_SUSFS_SPOOF_CMDLINE_OR_BOOTCONFIG
	bool "SUSFS cmdline spoofing"
	depends on KSU_SUSFS
	default n

config KSU_SUSFS_OPEN_REDIRECT
	bool "SUSFS open redirect"
	depends on KSU_SUSFS
	default n

config KSU_SUSFS_SUS_MAP
	bool "SUSFS map hiding"
	depends on KSU_SUSFS
	default n
'''
    if "\nendmenu" not in text:
        raise SystemExit("KSU Kconfig endmenu not found")
    text = text.replace("\nendmenu", block + "\nendmenu", 1)
    path.write_text(text)
    print("✅ Déclarations Kconfig SUSFS ajoutées")
else:
    print("✅ Déclarations Kconfig SUSFS déjà présentes")
PYEOF_KCONFIG

printf "\nobj-\$(CONFIG_KSU) += kernelsu/\n" >> drivers/Makefile
sed -i "/endmenu/i\source \"drivers/kernelsu/Kconfig\"" drivers/Kconfig
echo "✅ KernelSU intégré"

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

CONFIG_NAME="vendor/lito-perf_defconfig"
OVERLAY_CONFIG="vendor/ext_config/debug-lito-kiev.config"
echo "Config de base   : $CONFIG_NAME"
echo "Fragment overlay : $OVERLAY_CONFIG"

make O=out LLVM=1 CROSS_COMPILE=$CROSS_COMPILE CROSS_COMPILE_ARM32=$CROSS_COMPILE_ARM32 \
    $CONFIG_NAME $OVERLAY_CONFIG
make O=out LLVM=1 CROSS_COMPILE=$CROSS_COMPILE CROSS_COMPILE_ARM32=$CROSS_COMPILE_ARM32 \
    olddefconfig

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

set +e
./scripts/config --file out/.config \
    --enable KSU \
    --disable KSU_HACK_ARM64_BRANCH_LINK \
    --enable KSU_TAMPER_SYSCALL_TABLE \
    --disable KSU_KPROBES_KSUD \
    --enable KSU_LSM_SECURITY_HOOKS \
    --enable KSU_FEATURE_SULOG \
    --enable KSU_FEATURE_ADBROOT \
    --enable KSU_SUSFS \
    --enable KSU_SUSFS_ENABLE_LOG \
    --enable KSU_SUSFS_SUS_PATH \
    --enable KSU_SUSFS_SUS_MOUNT \
    --enable KSU_SUSFS_SUS_KSTAT \
    --enable KSU_SUSFS_SPOOF_UNAME \
    --enable KSU_SUSFS_TRY_UMOUNT \
    --enable KSU_SUSFS_HIDE_KSU_SUSFS_SYMBOLS \
    --enable KSU_SUSFS_SPOOF_CMDLINE_OR_BOOTCONFIG \
    --disable KSU_SUSFS_OPEN_REDIRECT \
    --disable KSU_SUSFS_SUS_MAP \
    --enable KALLSYMS \
    --enable KALLSYMS_ALL \
    --disable KPROBES \
    --disable HAVE_KPROBES \
    --disable KPROBE_EVENTS \
    --enable THREAD_INFO_IN_TASK \
    --disable CC_WERROR
set -e

echo "=== Config KernelSU ==="
grep "CONFIG_KSU" out/.config || echo "⚠️ Aucune option KSU"
make O=out LLVM=1 CROSS_COMPILE=$CROSS_COMPILE CROSS_COMPILE_ARM32=$CROSS_COMPILE_ARM32 olddefconfig

echo "=== Config finale ==="
if ! grep "CONFIG_KSU" out/.config; then
    echo "❌ Aucune option KSU dans out/.config apres olddefconfig"
    echo "--- dependances declarees dans le Kconfig du driver ---"
    grep -n "depends on\|select\|^config KSU$" /tmp/KernelSU/kernel/Kconfig | head -30 || true
    echo "--- SECURITY / SELINUX / SECCOMP / OVERLAY_FS ---"
    grep -E "^(# )?CONFIG_(SECURITY|SECURITY_SELINUX|SECCOMP|OVERLAY_FS)[= ]" out/.config || true
    exit 1
fi

grep -q '^CONFIG_KSU_SUSFS=y$' out/.config || { echo "❌ KSU_SUSFS pas activé"; exit 1; }
grep -q '^CONFIG_KSU_SUSFS_SUS_PATH=y$' out/.config || { echo "❌ KSU_SUSFS_SUS_PATH pas activé"; exit 1; }
grep -q '^CONFIG_KSU_SUSFS_ENABLE_LOG=y$' out/.config || { echo "❌ KSU_SUSFS_ENABLE_LOG pas activé"; exit 1; }
grep -q '^CONFIG_KSU_TAMPER_SYSCALL_TABLE=y$' out/.config || { echo "❌ KSU_TAMPER_SYSCALL_TABLE pas activé"; exit 1; }

for symbol in \
    KSU_SUSFS_SUS_MOUNT \
    KSU_SUSFS_SUS_KSTAT \
    KSU_SUSFS_SPOOF_UNAME \
    KSU_SUSFS_TRY_UMOUNT \
    KSU_SUSFS_SPOOF_CMDLINE_OR_BOOTCONFIG; do
    if grep -q "^CONFIG_${symbol}=y$" out/.config; then
        echo "✅ CONFIG_${symbol} activé"
    else
        echo "❌ CONFIG_${symbol} manquant"
        exit 1
    fi
done

for symbol in \
    KSU_SUSFS_OPEN_REDIRECT \
    KSU_SUSFS_SUS_MAP; do
    if grep -q "^CONFIG_${symbol}=y$" out/.config; then
        echo "❌ CONFIG_${symbol} ne doit pas être activé"
        exit 1
    fi
done

if grep -q "^CONFIG_KSU_SUSFS_HIDE_KSU_SUSFS_SYMBOLS=y$" out/.config; then
    echo "✅ CONFIG_KSU_SUSFS_HIDE_KSU_SUSFS_SYMBOLS activé"
else
    echo "❌ CONFIG_KSU_SUSFS_HIDE_KSU_SUSFS_SYMBOLS manquant"
    exit 1
fi

echo "✅ Profil validé : SUS_PATH + core + logs + SUS_MOUNT + SUS_KSTAT + TRY_UMOUNT + SPOOF_UNAME + HIDE_KSU_SUSFS_SYMBOLS + SPOOF_CMDLINE_OR_BOOTCONFIG"

# ==================== 5. PATCH SIGNATURES MODULE ====================
sed -i 's/if (!check_version(/if (0 \&\& !check_version(/g' kernel/module.c

# ==================== 6. PATCH TACTILE ====================
echo "=== Patch tactile ==="
if [ -f "techpack/display/msm/msm_drv.c" ]; then
    if ! grep -q "panel_register_notifier" techpack/display/msm/msm_drv.c; then
        printf "\n/* --- Début Patch Tactile --- */\n#include <linux/notifier.h>\n#include <linux/module.h>\nstatic BLOCKING_NOTIFIER_HEAD(motorola_panel_notifier_list);\nint panel_register_notifier(struct notifier_block *nb) {\nreturn blocking_notifier_chain_register(&motorola_panel_notifier_list, nb);\n}\nEXPORT_SYMBOL(panel_register_notifier);\nint panel_unregister_notifier(struct notifier_block *nb) {\nreturn blocking_notifier_chain_unregister(&motorola_panel_notifier_list, nb);\n}\nEXPORT_SYMBOL(panel_unregister_notifier);\nvoid touch_set_state(int state) { return; }\nEXPORT_SYMBOL(touch_set_state);\n/* --- Fin Patch Tactile --- */\n" >> techpack/display/msm/msm_drv.c
        echo "✅ Patch tactile appliqué"
    fi
fi

# ==================== 6b. HOOKS MANUELS KERNELSU ====================
# CORRECTION C2 : insertion ciblee dans SYSCALL_DEFINE4(reboot...) uniquement.
# L'ancien sed inserait apres CHAQUE "int ret = 0;" du fichier.
echo "=== Application des hooks manuels KernelSU ==="
python3 - <<'PYEOF_REBOOT'
from pathlib import Path
import re

path = Path("kernel/reboot.c")
text = path.read_text()

if "ksu_handle_sys_reboot" in text:
    print("✅ Hook sys_reboot déjà présent")
    raise SystemExit(0)

m = re.search(r'SYSCALL_DEFINE4\(reboot,[^)]*\)\s*\{', text)
if not m:
    raise SystemExit("❌ SYSCALL_DEFINE4(reboot...) introuvable dans kernel/reboot.c")

r = re.search(r'[ \t]*int ret = 0;[^\n]*\n', text[m.end():])
if not r:
    raise SystemExit("❌ 'int ret = 0;' introuvable dans la fonction reboot")

hook = ("#if defined(CONFIG_KSU) && !defined(CONFIG_KSU_KPROBES_KSUD)\n"
        "\tksu_handle_sys_reboot(magic1, magic2, cmd, &arg);\n"
        "#endif\n")
pos = m.end() + r.end()
text = text[:pos] + hook + text[pos:]

decl = ("#if defined(CONFIG_KSU) && !defined(CONFIG_KSU_KPROBES_KSUD)\n"
        "extern int ksu_handle_sys_reboot(int, int, unsigned int, void __user **);\n"
        "#endif\n")
text = text[:m.start()] + decl + text[m.start():]

path.write_text(text)
print("✅ Hook sys_reboot inséré (fonction reboot uniquement)")
PYEOF_REBOOT

NB_HOOKS=$(grep -c "ksu_handle_sys_reboot(magic1" kernel/reboot.c || true)
if [ "$NB_HOOKS" != "1" ]; then
    echo "❌ $NB_HOOKS appel(s) du hook sys_reboot au lieu de 1"
    grep -n "ksu_handle_sys_reboot" kernel/reboot.c || true
    exit 1
fi
echo "✅ Hook sys_reboot : 1 appel, bien placé"

# ==================== 7. COMPILATION ====================
# CORRECTION C1 : avec pipefail, un echec de make n'est plus avale par tee.
echo "=== Compilation du noyau ==="
if ! make O=out LLVM=1 CROSS_COMPILE=$CROSS_COMPILE CROSS_COMPILE_ARM32=$CROSS_COMPILE_ARM32 \
        -j"$(nproc)" Image 2>&1 | tee build.log; then
    echo "❌ BUILD FAILED (make a renvoyé une erreur)"
    grep -i "error:" build.log | head -50 || true
    exit 1
fi

if [ ! -f "out/arch/arm64/boot/Image" ]; then
    echo "❌ BUILD FAILED : Image absent"
    grep -i "error:" build.log | head -50 || true
    exit 1
fi
echo "✅ Compilation noyau réussie"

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
NDK_DIR=$(ls -d android-ndk-* 2>/dev/null | head -1 || true)
export ANDROID_NDK_ROOT="$GITHUB_WORKSPACE/$NDK_DIR"
export AARCH64_CLANG_PATH="$ANDROID_NDK_ROOT/toolchains/llvm/prebuilt/linux-x86_64/bin/aarch64-linux-android26-clang"
export AARCH64_CLANGXX_PATH="$ANDROID_NDK_ROOT/toolchains/llvm/prebuilt/linux-x86_64/bin/aarch64-linux-android26-clang++"
export AR_PATH="$ANDROID_NDK_ROOT/toolchains/llvm/prebuilt/linux-x86_64/bin/llvm-ar"
export BINDGEN_EXTRA_CLANG_ARGS_aarch64_linux_android="--sysroot=$ANDROID_NDK_ROOT/toolchains/llvm/prebuilt/linux-x86_64/sysroot -I$ANDROID_NDK_ROOT/toolchains/llvm/prebuilt/linux-x86_64/sysroot/usr/include/aarch64-linux-android"

rm -rf "$GITHUB_WORKSPACE/ksud-src"
clone_ksu "$GITHUB_WORKSPACE/ksud-src"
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
# CORRECTION C3 : Google Drive au lieu de mirrorbits (404 -> curl 22).
cd "$GITHUB_WORKSPACE"

echo "=== Téléchargement des images depuis Google Drive ==="

BOOT_FILE_ID="${BOOT_FILE_ID:-1AhWuM99TFBEBLHHPzJSjbSh3rKx7UGis}"
DTBO_FILE_ID="${DTBO_FILE_ID:-11451aa0CCzyVtNTYOK2n6oH6E0PT-2NX}"

# --- gdown : installation compatible PEP 668 (ubuntu-24.04) ---
if python3 -m pip install --quiet --upgrade --user gdown 2>/dev/null; then
    GDOWN="python3 -m gdown"
elif python3 -m pip install --quiet --upgrade --user --break-system-packages gdown; then
    GDOWN="python3 -m gdown"
else
    echo "[i] pip système verrouillé, repli sur un venv"
    sudo apt-get install -y python3-venv
    python3 -m venv /tmp/gdown-venv
    /tmp/gdown-venv/bin/pip install --quiet --upgrade gdown
    GDOWN="/tmp/gdown-venv/bin/gdown"
fi
$GDOWN --version

# --- téléchargement avec retries ---
gdrive_fetch() {          # $1 = file id, $2 = destination
    local id="$1" out="$2" try
    for try in 1 2 3; do
        rm -f "$out"
        if $GDOWN "https://drive.google.com/uc?id=${id}" -O "$out" && [ -s "$out" ]; then
            return 0
        fi
        echo "⚠️ tentative $try échouée pour $out"
        sleep 5
    done
    return 1
}

# --- garde-fou : une page HTML ne doit pas passer pour une image ---
check_magic() {           # $1 = fichier, $2 = magics hex (virgule), $3 = label
    python3 - "$1" "$2" "$3" <<'PY'
import sys
path, magics, label = sys.argv[1], sys.argv[2].split(','), sys.argv[3]
with open(path, 'rb') as f:
    head = f.read(64)
for m in magics:
    if head.startswith(bytes.fromhex(m)):
        print(f"OK {label} : magic {m}")
        sys.exit(0)
print(f"ERREUR {label} : magic inattendu {head[:8]!r}")
print("   debut du fichier :", head[:64])
sys.exit(1)
PY
}

gdrive_fetch "$BOOT_FILE_ID" boot-stock.img || { echo "❌ boot.img : téléchargement échoué (partage / quota / ID)"; exit 1; }
check_magic boot-stock.img 414e44524f494421 "boot-stock.img"
echo "✅ boot-stock.img : $(du -h boot-stock.img | cut -f1)"

gdrive_fetch "$DTBO_FILE_ID" dtbo-stock.img || { echo "❌ dtbo.img : téléchargement échoué (partage / quota / ID)"; exit 1; }
check_magic dtbo-stock.img d7b7ab1e,d00dfeed "dtbo-stock.img"
echo "✅ dtbo-stock.img : $(du -h dtbo-stock.img | cut -f1)"

mkdir -p repack
cp boot-stock.img repack/boot.img
wget -q https://github.com/topjohnwu/Magisk/releases/download/v27.0/Magisk-v27.0.apk -O Magisk-v27.0.apk
unzip -q Magisk-v27.0.apk lib/x86_64/libmagiskboot.so
mv lib/x86_64/libmagiskboot.so repack/magiskboot
chmod +x repack/magiskboot
rm -rf Magisk-v27.0.apk lib/
cd repack

# CORRECTION C4 : unpack fail-fast
if ! ./magiskboot unpack boot.img; then
    echo "❌ magiskboot unpack a échoué"
    exit 1
fi

cp "$GITHUB_WORKSPACE/kernel_sources/out/arch/arm64/boot/Image" kernel

./magiskboot cpio ramdisk.cpio \
    "mkdir 0755 data" \
    "mkdir 0755 data/adb" \
    "mkdir 0755 data/adb/ksud" \
    "add 0755 data/adb/ksud/ksud $GITHUB_WORKSPACE/ksud"

cp "$GITHUB_WORKSPACE/ksud" local_su_binary
chmod 755 local_su_binary
./magiskboot cpio ramdisk.cpio \
    "mkdir 0755 system" \
    "mkdir 0755 system/bin" \
    "add 06755 system/bin/su ./local_su_binary"
rm -f local_su_binary

./magiskboot repack boot.img new-boot.img
mv new-boot.img ../final_boot.img
cd ..

cp out/System.map "$GITHUB_WORKSPACE/output/System.map" 2>/dev/null || true
cp out/.config "$GITHUB_WORKSPACE/output/dotconfig" 2>/dev/null || true
grep -cE '^[ \t]*#define[ \t]+CMD_SUSFS_' include/linux/susfs_def.h > "$GITHUB_WORKSPACE/output/nb-cmd-susfs.txt" 2>/dev/null || true

# ==================== 10. SORTIE ====================
mkdir -p output
cp final_boot.img output/Backslashxx-SuSFS-IOCTL-boot.img
# CORRECTION C5 : dtbo valide des l'etape 9, on ne masque plus l'echec
cp dtbo-stock.img output/dtbo.img
cp kernel_sources/build.log output/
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
