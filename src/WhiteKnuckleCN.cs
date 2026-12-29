using System;
using System.Collections;
using System.Collections.Generic;
using System.IO;
using System.Linq;
using System.Reflection;
using System.Text;
using System.Text.RegularExpressions;
using BepInEx;
using BepInEx.Configuration;
using BepInEx.Logging;
using HarmonyLib;
using Newtonsoft.Json;
using TMPro;
using UnityEngine;
using UnityEngine.SceneManagement;
using UnityEngine.TextCore.LowLevel;
using UnityEngine.UI;
using Febucci.UI.Core;

namespace WhiteKnuckleCN
{
    [BepInPlugin("com.kiminei.whiteknuckle.cn", "White Knuckle Simplified Chinese", "1.0.38")]
    public class Plugin : BaseUnityPlugin
    {
        public static Plugin Instance;
        public static ManualLogSource Log;
        public static bool TranslationEnabled = true;

        public static string PluginDir;
        public static TMP_FontAsset CjkTmpFont;
        public static TMP_FontAsset CjkTmpFontCompact;
        public static TMP_FontAsset CjkTmpFontTiny;
        public static Font CjkLegacyFont;

        // Dictionaries
        public static Dictionary<string, string> ExactMap = new Dictionary<string, string>(StringComparer.Ordinal);
        public static Dictionary<string, string> LowerMap = new Dictionary<string, string>(StringComparer.OrdinalIgnoreCase);
        public static Dictionary<string, Dictionary<string, string>> LocGroupMap = new Dictionary<string, Dictionary<string, string>>(StringComparer.OrdinalIgnoreCase);
        public static Dictionary<string, string> LoreDocMap = new Dictionary<string, string>(StringComparer.OrdinalIgnoreCase);
        public static List<RegexRule> RegexRules = new List<RegexRule>();

        // Bounded O(1) caches to reduce repeated dictionary/regex work
        private static readonly HashSet<string> MissCache = new HashSet<string>(StringComparer.Ordinal);
        private static readonly Dictionary<string, string> HitCache = new Dictionary<string, string>(StringComparer.Ordinal);
        private static readonly TimeSpan RegexTimeout = TimeSpan.FromMilliseconds(150);
        private static readonly Regex FastSkipRe = new Regex(
            @"^[\d\.\,\:\;\-\+\/\%\s\(\)\[\]xX]+(?:hz|fps|ms|mb|gb|kb|db|px|m|cm|mm|km|s|m/s)?$",
            RegexOptions.Compiled | RegexOptions.IgnoreCase,
            TimeSpan.FromMilliseconds(100)
        );

        // Untranslated capture (flushed on Quit)
        private static readonly HashSet<string> UntranslatedSeen = new HashSet<string>(StringComparer.Ordinal);
        private static readonly object UntranslatedLock = new object();
        private static bool untranslatedDirty = false;
        private static bool dumpUntranslated = true;

        private static readonly HashSet<int> PatchedFontIds = new HashSet<int>();
        private static readonly HashSet<int> PatchedAssetIds = new HashSet<int>();

        // Reentrancy guard
        [ThreadStatic]
        private static bool _inTranslate;

        private ConfigEntry<bool> cfgEnabled;
        private ConfigEntry<bool> cfgDumpUntranslated;
        private ConfigEntry<string> cfgFontPath;

        public class RegexRule
        {
            public string pattern;
            public string replacement;
            [JsonIgnore]
            public Regex compiled;
        }

        private void Awake()
        {
            Instance = this;
            Log = Logger;
            PluginDir = Path.GetDirectoryName(Info.Location);

            cfgEnabled = Config.Bind("General", "Enabled", true, "Enable Simplified Chinese translation on startup.");
            cfgDumpUntranslated = Config.Bind("General", "LogUntranslated", true, "Write untranslated English UI strings to untranslated.log on exit.");
            cfgFontPath = Config.Bind("Font", "FontPath", "", "Optional custom .ttf/.otf font path. Leave empty to auto-use plugin font.ttf or Windows DengXian/MSYH/SimHei.");

            TranslationEnabled = cfgEnabled.Value;
            dumpUntranslated = cfgDumpUntranslated.Value;

            if (!TranslationEnabled)
            {
                Log.LogInfo("WhiteKnuckleCN v1.0.38 is disabled in config; skipping dictionary/font/Harmony initialization.");
                return;
            }

            LoadAllDictionaries();
            InitCjkFonts();

            var harmony = new Harmony("com.kiminei.whiteknuckle.cn");
            ApplyHarmonyPatches(harmony);

            SceneManager.sceneLoaded += OnSceneLoaded;

            Log.LogInfo("WhiteKnuckleCN v1.0.38 loaded. Exact=" + ExactMap.Count +
                        ", LocGroups=" + LocGroupMap.Count +
                        ", LoreDocs=" + LoreDocMap.Count +
                        ", Regex=" + RegexRules.Count +
                        ", FontOK=" + (CjkTmpFont != null) +
                        ", CompactFontOK=" + (CjkTmpFontCompact != null) +
                        ", TinyFontOK=" + (CjkTmpFontTiny != null));
        }

        private int _patchRequested = 0;
        private int _patchApplied = 0;
        private readonly List<string> _patchMissing = new List<string>();

        private void ApplyHarmonyPatches(Harmony harmony)
        {
            _patchRequested = 0;
            _patchApplied = 0;
            _patchMissing.Clear();

            TryPatchPrefix(harmony, typeof(TMP_Text), "set_text", new[] { typeof(string) }, typeof(Patches), "Prefix_TMP_SetText");
            TryPatchPrefix(harmony, typeof(TMP_Text), "SetText", new[] { typeof(string) }, typeof(Patches), "Prefix_TMP_SetText");
            TryPatchPrefix(harmony, typeof(TMP_Text), "SetText", new[] { typeof(string), typeof(bool) }, typeof(Patches), "Prefix_TMP_SetText");
            TryPatchPostfix(harmony, typeof(TextMeshProUGUI), "OnEnable", Type.EmptyTypes, typeof(Patches), "Postfix_TMP_OnEnable");
            TryPatchPostfix(harmony, typeof(TextMeshPro), "OnEnable", Type.EmptyTypes, typeof(Patches), "Postfix_TMP_OnEnable");

            TryPatchPrefix(harmony, typeof(TAnimCore), "SetText", new[] { typeof(string) }, typeof(Patches), "Prefix_TAnim_SetText");
            TryPatchPrefix(harmony, typeof(TAnimCore), "SetText", new[] { typeof(string), typeof(bool) }, typeof(Patches), "Prefix_TAnim_SetText");
            TryPatchPrefix(harmony, typeof(TypewriterCore), "ShowText", new[] { typeof(string) }, typeof(Patches), "Prefix_TAnim_SetText");

            TryPatchPrefix(harmony, typeof(Text), "set_text", new[] { typeof(string) }, typeof(Patches), "Prefix_LegacyText_SetText");
            TryPatchPostfix(harmony, typeof(Text), "OnEnable", Type.EmptyTypes, typeof(Patches), "Postfix_LegacyText_OnEnable");
            TryPatchPostfix(harmony, typeof(OS_File), "Initialize", new[] { typeof(OS_Filesystem.FileInfo), typeof(OS_Folder), typeof(OS_Manager) }, typeof(Patches), "Postfix_OS_File_Initialize");
            TryPatchPostfix(harmony, typeof(TextAsset), "get_text", Type.EmptyTypes, typeof(Patches), "Postfix_TextAsset_GetText");

            TryPatchPostfix(harmony, typeof(CL_LocalizationManager), "LoadLocalization", new[] { typeof(string), typeof(bool) }, typeof(Patches), "Postfix_LoadLocalization");
            TryPatchPostfix(harmony, typeof(CL_LocalizationManager), "GetLocalization", new[] { typeof(string), typeof(string) }, typeof(Patches), "Postfix_GetLocalization2");
            TryPatchPostfix(harmony, typeof(CL_LocalizationManager), "GetLocalization", new[] { typeof(string) }, typeof(Patches), "Postfix_GetLocalization1");
            TryPatchPostfix(harmony, typeof(CL_AssetManager), "Initialize", Type.EmptyTypes, typeof(Patches), "Postfix_AssetManager_Init");
            TryPatchPrefix(harmony, typeof(UT_TextScrawl), "ShowText", new[] { typeof(string) }, typeof(Patches), "Prefix_SingleString");
            TryPatchPrefix(harmony, typeof(OS_Tooltip_Manager), "ShowTip", new[] { typeof(string), typeof(Vector2), typeof(bool) }, typeof(Patches), "Prefix_SingleString");
            TryPatchPrefix(harmony, typeof(CL_UIManager), "SetDescription", new[] { typeof(string) }, typeof(Patches), "Prefix_SingleString");
            TryPatchPrefix(harmony, typeof(CL_AchievementManager), "ShowAchievement", new[] { typeof(string) }, typeof(Patches), "Prefix_SingleString");
            TryPatchPrefix(harmony, typeof(UI_ProgressionPopup), "UpdateInformation", new[] { typeof(Sprite), typeof(string), typeof(string) }, typeof(Patches), "Prefix_ProgressionPopup_UpdateInfo");
            TryPatchPostfix(harmony, typeof(Trinket), "GetDescription", Type.EmptyTypes, typeof(Patches), "Postfix_Trinket_GetDescription");
            TryPatchPostfix(harmony, typeof(Trinket), "GetLockedDescription", Type.EmptyTypes, typeof(Patches), "Postfix_Trinket_GetDescription");
            TryPatchPostfix(harmony, typeof(Perk), "GetTitle", new[] { typeof(bool) }, typeof(Patches), "Postfix_Perk_GetTitle");
            TryPatchPostfix(harmony, typeof(HandItem_Note), "Initialize", new[] { typeof(Item), typeof(ENT_Player.Hand) }, typeof(Patches), "Postfix_HandItem_Note_Initialize");
            TryPatchPostfix(harmony, typeof(App_DocumentReader), "UpdatePageData", Type.EmptyTypes, typeof(Patches), "Postfix_App_DocumentReader_UpdatePageData");
            // Ensure Play button translation happens AFTER multiplayer mod checks Play.text == "Play"
            TryPatchPostfixLowPriority(harmony, typeof(UI_GamemodeScreen), "Initialize", new[] { typeof(M_Gamemode) }, typeof(Patches), "Postfix_GamemodeScreen_Init");

            Log.LogInfo("Harmony patches: " + _patchApplied + "/" + _patchRequested + " applied" +
                        (_patchMissing.Count > 0 ? (", missing: " + string.Join(", ", _patchMissing.ToArray())) : "."));
        }

        private void TryPatchPostfixLowPriority(Harmony h, Type targetType, string methodName, Type[] paramTypes, Type patchType, string patchMethod)
        {
            _patchRequested++;
            try
            {
                MethodInfo orig = AccessTools.Method(targetType, methodName, paramTypes);
                MethodInfo patch = AccessTools.Method(patchType, patchMethod);
                if (orig != null && patch != null)
                {
                    var hm = new HarmonyMethod(patch);
                    hm.priority = Priority.Last;
                    h.Patch(orig, postfix: hm);
                    _patchApplied++;
                }
                else
                {
                    _patchMissing.Add(targetType.Name + "." + methodName);
                }
            }
            catch (Exception ex)
            {
                _patchMissing.Add(targetType.Name + "." + methodName);
                Log.LogWarning("Skip low-prio postfix " + targetType.Name + "." + methodName + ": " + ex.Message);
            }
        }

        private void TryPatchPrefix(Harmony h, Type targetType, string methodName, Type[] paramTypes, Type patchType, string patchMethod)
        {
            _patchRequested++;
            try
            {
                MethodInfo orig = AccessTools.Method(targetType, methodName, paramTypes);
                MethodInfo patch = AccessTools.Method(patchType, patchMethod);
                if (orig != null && patch != null)
                {
                    h.Patch(orig, prefix: new HarmonyMethod(patch));
                    _patchApplied++;
                }
                else
                {
                    _patchMissing.Add(targetType.Name + "." + methodName);
                }
            }
            catch (Exception ex)
            {
                _patchMissing.Add(targetType.Name + "." + methodName);
                Log.LogWarning("Skip prefix " + targetType.Name + "." + methodName + ": " + ex.Message);
            }
        }

        private void TryPatchPostfix(Harmony h, Type targetType, string methodName, Type[] paramTypes, Type patchType, string patchMethod)
        {
            _patchRequested++;
            try
            {
                MethodInfo orig = AccessTools.Method(targetType, methodName, paramTypes);
                MethodInfo patch = AccessTools.Method(patchType, patchMethod);
                if (orig != null && patch != null)
                {
                    h.Patch(orig, postfix: new HarmonyMethod(patch));
                    _patchApplied++;
                }
                else
                {
                    _patchMissing.Add(targetType.Name + "." + methodName);
                }
            }
            catch (Exception ex)
            {
                _patchMissing.Add(targetType.Name + "." + methodName);
                Log.LogWarning("Skip postfix " + targetType.Name + "." + methodName + ": " + ex.Message);
            }
        }

        private void OnSceneLoaded(Scene scene, LoadSceneMode mode)
        {
            InjectFontsIntoAllLoadedTMPFonts();
            PatchLoadedScriptableAssets();
            PatchActiveSceneTexts();
            TryPatchCurrentLocalization();
        }

        private void OnApplicationQuit()
        {
            if (untranslatedDirty) FlushUntranslatedLog();
        }

        public static void LoadAllDictionaries()
        {
            ExactMap.Clear();
            LowerMap.Clear();
            LocGroupMap.Clear();
            LoreDocMap.Clear();
            RegexRules.Clear();
            MissCache.Clear();
            HitCache.Clear();

            string uiPath = Path.Combine(PluginDir, "zh_ui.json");
            if (File.Exists(uiPath))
            {
                try
                {
                    var dict = JsonConvert.DeserializeObject<Dictionary<string, string>>(File.ReadAllText(uiPath, Encoding.UTF8));
                    if (dict != null)
                    {
                        foreach (var kv in dict)
                        {
                            if (string.IsNullOrEmpty(kv.Key) || string.IsNullOrEmpty(kv.Value)) continue;
                            string normKey = NormalizeNewlines(kv.Key).Trim();
                            string val = NormalizeNewlines(kv.Value);
                            ExactMap[normKey] = val;
                            if (!LowerMap.ContainsKey(normKey)) LowerMap[normKey] = val;
                        }
                    }
                }
                catch (Exception ex) { Log.LogError("Failed to load zh_ui.json: " + ex); }
            }

            string locPath = Path.Combine(PluginDir, "zh_loc.json");
            if (File.Exists(locPath))
            {
                try
                {
                    var dict = JsonConvert.DeserializeObject<Dictionary<string, Dictionary<string, string>>>(File.ReadAllText(locPath, Encoding.UTF8));
                    if (dict != null)
                    {
                        foreach (var g in dict)
                        {
                            var inner = new Dictionary<string, string>(StringComparer.OrdinalIgnoreCase);
                            if (g.Value != null)
                            {
                                foreach (var kv in g.Value)
                                {
                                    if (!string.IsNullOrEmpty(kv.Key) && !string.IsNullOrEmpty(kv.Value))
                                        inner[kv.Key] = kv.Value;
                                }
                            }
                            LocGroupMap[g.Key] = inner;
                        }
                    }
                }
                catch (Exception ex) { Log.LogError("Failed to load zh_loc.json: " + ex); }
            }

            string lorePath = Path.Combine(PluginDir, "zh_lore.json");
            if (File.Exists(lorePath))
            {
                try
                {
                    var dict = JsonConvert.DeserializeObject<Dictionary<string, string>>(File.ReadAllText(lorePath, Encoding.UTF8));
                    if (dict != null)
                    {
                        foreach (var kv in dict)
                        {
                            if (!string.IsNullOrEmpty(kv.Key) && !string.IsNullOrEmpty(kv.Value))
                                LoreDocMap[kv.Key] = kv.Value;
                        }
                    }
                }
                catch (Exception ex) { Log.LogError("Failed to load zh_lore.json: " + ex); }
            }

            string regexPath = Path.Combine(PluginDir, "zh_regex.json");
            if (File.Exists(regexPath))
            {
                try
                {
                    var list = JsonConvert.DeserializeObject<List<RegexRule>>(File.ReadAllText(regexPath, Encoding.UTF8));
                    if (list != null)
                    {
                        foreach (var r in list)
                        {
                            if (r == null || string.IsNullOrEmpty(r.pattern) || r.replacement == null) continue;
                            try
                            {
                                r.compiled = new Regex(r.pattern, RegexOptions.Compiled | RegexOptions.IgnoreCase, RegexTimeout);
                                RegexRules.Add(r);
                            }
                            catch (Exception rex) { Log.LogWarning("Bad regex '" + r.pattern + "': " + rex.Message); }
                        }
                    }
                }
                catch (Exception ex) { Log.LogError("Failed to load zh_regex.json: " + ex); }
            }
        }

        private static TMP_FontAsset CreateCjkFontVariant(string fontPath, float scale, float alignAscentRatio, string assetName)
        {
            var fontAsset = TMP_FontAsset.CreateFontAsset(
                fontPath, 0, 42, 4,
                GlyphRenderMode.SDFAA, 1024, 1024
            );
            if (fontAsset == null) return null;

            if (Math.Abs(scale - 1f) > 0.001f || alignAscentRatio > 0f)
            {
                var fi = fontAsset.faceInfo;
                if (scale > 0f && Math.Abs(scale - 1f) > 0.001f)
                    fi.scale = scale;
                if (alignAscentRatio > 0f && fi.pointSize > 0f && fi.scale > 0f)
                {
                    float targetRawAscent = fi.pointSize * alignAscentRatio / fi.scale;
                    if (fi.ascentLine < targetRawAscent)
                        fi.ascentLine = targetRawAscent;
                }
                fontAsset.faceInfo = fi;
            }

            fontAsset.isMultiAtlasTexturesEnabled = true;
            fontAsset.name = assetName;
            fontAsset.hideFlags = HideFlags.HideAndDontSave;
            DontDestroyOnLoad(fontAsset);
            return fontAsset;
        }

        private void InitCjkFonts()
        {
            string[] candidates = new[]
            {
                cfgFontPath.Value,
                Path.Combine(PluginDir, "font.ttf"),
                Path.Combine(PluginDir, "font.otf"),
                @"C:\Windows\Fonts\Deng.ttf",
                @"C:\Windows\Fonts\msyh.ttc",
                @"C:\Windows\Fonts\simhei.ttf",
                @"C:\Windows\Fonts\Dengb.ttf",
                @"C:\Windows\Fonts\simsun.ttc"
            };

            string chosenPath = null;
            foreach (string c in candidates)
            {
                if (string.IsNullOrEmpty(c) || !File.Exists(c)) continue;
                try
                {
                    var fontAsset = CreateCjkFontVariant(c, 1f, 0f, "WhiteKnuckleCN_CJK_SDF");
                    if (fontAsset != null)
                    {
                        CjkTmpFont = fontAsset;
                        chosenPath = c;
                        Log.LogInfo("Created Dynamic CJK TMP_FontAsset from: " + c);
                        break;
                    }
                }
                catch (Exception ex)
                {
                    Log.LogWarning("TMP_FontAsset.CreateFontAsset failed for '" + c + "', trying next fallback: " + ex.Message);
                }
            }

            if (!string.IsNullOrEmpty(chosenPath))
            {
                try
                {
                    // Compact variant (scale 0.62, ascent aligned to m3x6wk 0.666) for notes, document reader, QuietOS, Lookout 7, goth-byte
                    CjkTmpFontCompact = CreateCjkFontVariant(chosenPath, 0.62f, 0.666f, "WhiteKnuckleCN_CJK_Compact_SDF");
                }
                catch (Exception ex)
                {
                    Log.LogWarning("Failed to create compact CJK fallback variant: " + ex.Message);
                }

                try
                {
                    // Tiny variant (scale 0.48) for low-scale handwriting and Rho glyph fonts
                    CjkTmpFontTiny = CreateCjkFontVariant(chosenPath, 0.48f, 0f, "WhiteKnuckleCN_CJK_Tiny_SDF");
                }
                catch (Exception ex)
                {
                    Log.LogWarning("Failed to create tiny CJK fallback variant: " + ex.Message);
                }
            }

            try
            {
                CjkLegacyFont = Font.CreateDynamicFontFromOSFont(new[] { "DengXian", "Microsoft YaHei", "SimHei", "SimSun" }, 24);
                if (CjkLegacyFont != null)
                {
                    CjkLegacyFont.hideFlags = HideFlags.HideAndDontSave;
                    DontDestroyOnLoad(CjkLegacyFont);
                }
            }
            catch (Exception ex)
            {
                Log.LogWarning("CreateDynamicFontFromOSFont failed: " + ex.Message);
            }

            InjectFontsIntoAllLoadedTMPFonts();
        }

        private static bool IsOurCjkFont(TMP_FontAsset f)
        {
            return f != null && (f == CjkTmpFont || f == CjkTmpFontCompact || f == CjkTmpFontTiny);
        }

        private static TMP_FontAsset SelectCjkFallbackFor(TMP_FontAsset target)
        {
            if (target == null) return CjkTmpFont;
            string n = target.name ?? "";
            if (n.IndexOf("Rho SDF", StringComparison.OrdinalIgnoreCase) >= 0)
                return CjkTmpFontTiny ?? CjkTmpFontCompact ?? CjkTmpFont;
            if (n.IndexOf("m3x6", StringComparison.OrdinalIgnoreCase) >= 0 ||
                n.IndexOf("Lookout 7", StringComparison.OrdinalIgnoreCase) >= 0 ||
                n.IndexOf("goth-byte", StringComparison.OrdinalIgnoreCase) >= 0)
                return CjkTmpFontCompact ?? CjkTmpFont;

            var fi = target.faceInfo;
            float pt = fi.pointSize;
            float sc = fi.scale > 0f ? fi.scale : 1f;
            if (pt > 0f)
            {
                float effCap = fi.capLine > 0f ? (fi.capLine / pt) * sc : sc * 0.67f;
                if (effCap < 0.36f)
                    return CjkTmpFontTiny ?? CjkTmpFontCompact ?? CjkTmpFont;
                if (effCap < 0.48f)
                    return CjkTmpFontCompact ?? CjkTmpFont;
            }
            return CjkTmpFont;
        }

        public static void EnsureFontFallback(TMP_FontAsset target)
        {
            if (target == null || CjkTmpFont == null || IsOurCjkFont(target)) return;
            try
            {
                int id = target.GetInstanceID();
                if (PatchedFontIds.Contains(id)) return;
                AddFallback(target);
                PatchedFontIds.Add(id);
            }
            catch { }
        }

        public static void InjectFontsIntoAllLoadedTMPFonts()
        {
            if (CjkTmpFont == null) return;
            try
            {
                if (TMP_Settings.instance != null)
                {
                    var globalFallbacks = TMP_Settings.fallbackFontAssets;
                    if (globalFallbacks != null && !globalFallbacks.Contains(CjkTmpFont))
                    {
                        globalFallbacks.Insert(0, CjkTmpFont);
                    }
                    var defFont = TMP_Settings.defaultFontAsset;
                    if (defFont != null) EnsureFontFallback(defFont);
                }

                var allFonts = Resources.FindObjectsOfTypeAll<TMP_FontAsset>();
                if (allFonts != null)
                {
                    foreach (var f in allFonts)
                    {
                        if (f == null || IsOurCjkFont(f)) continue;
                        int id = f.GetInstanceID();
                        if (PatchedFontIds.Contains(id)) continue;
                        AddFallback(f);
                        PatchedFontIds.Add(id);
                    }
                }
            }
            catch (Exception ex)
            {
                Log.LogWarning("InjectFonts warning: " + ex.Message);
            }
        }

        private static void AddFallback(TMP_FontAsset target)
        {
            if (target == null || IsOurCjkFont(target)) return;
            TMP_FontAsset chosen = SelectCjkFallbackFor(target);
            if (chosen == null) return;
            if (target.fallbackFontAssetTable == null)
                target.fallbackFontAssetTable = new List<TMP_FontAsset>();
            for (int i = target.fallbackFontAssetTable.Count - 1; i >= 0; i--)
            {
                var item = target.fallbackFontAssetTable[i];
                if (IsOurCjkFont(item) && item != chosen)
                    target.fallbackFontAssetTable.RemoveAt(i);
            }
            int idx = target.fallbackFontAssetTable.IndexOf(chosen);
            if (idx > 0)
                target.fallbackFontAssetTable.RemoveAt(idx);
            if (idx != 0)
                target.fallbackFontAssetTable.Insert(0, chosen);
        }

        public static void TryPatchCurrentLocalization()
        {
            if (!TranslationEnabled || LocGroupMap.Count == 0) return;
            try
            {
                var mgr = UnityEngine.Object.FindFirstObjectByType<CL_LocalizationManager>();
                if (mgr == null) return;
                PatchLocalizationInstance(mgr);
            }
            catch { }
        }

        public static void PatchLocalizationInstance(CL_LocalizationManager mgr)
        {
            if (mgr == null || !TranslationEnabled) return;
            try
            {
                FieldInfo curField = AccessTools.Field(typeof(CL_LocalizationManager), "currentLocalization");
                if (curField == null) return;
                object curLoc = curField.GetValue(mgr);
                if (curLoc == null) return;

                FieldInfo groupsField = AccessTools.Field(curLoc.GetType(), "textGroups");
                if (groupsField != null)
                {
                    var groups = groupsField.GetValue(curLoc) as IList;
                    if (groups != null)
                    {
                        int patched = 0;
                        foreach (object grp in groups)
                        {
                            if (grp == null) continue;
                            Type gt = grp.GetType();
                            FieldInfo idF = AccessTools.Field(gt, "id");
                            string gid = idF != null ? (idF.GetValue(grp) as string) : null;
                            if (string.IsNullOrEmpty(gid)) continue;

                            Dictionary<string, string> transLines;
                            if (!LocGroupMap.TryGetValue(gid, out transLines)) continue;

                            foreach (FieldInfo f in gt.GetFields(BindingFlags.Public | BindingFlags.NonPublic | BindingFlags.Instance))
                            {
                                object fv = f.GetValue(grp);
                                var dict = fv as IDictionary<string, string>;
                                if (dict != null)
                                {
                                    var keys = dict.Keys.ToList();
                                    foreach (string k in keys)
                                    {
                                        string tv;
                                        if (transLines.TryGetValue(k, out tv))
                                        {
                                            dict[k] = tv;
                                            patched++;
                                        }
                                    }
                                    continue;
                                }
                                var list = fv as IList;
                                if (list != null && list.Count > 0)
                                {
                                    foreach (object item in list)
                                    {
                                        if (item == null) continue;
                                        FieldInfo lid = AccessTools.Field(item.GetType(), "id");
                                        FieldInfo ltxt = AccessTools.Field(item.GetType(), "text");
                                        if (lid != null && ltxt != null)
                                        {
                                            string k = lid.GetValue(item) as string;
                                            string tv;
                                            if (!string.IsNullOrEmpty(k) && transLines.TryGetValue(k, out tv))
                                            {
                                                ltxt.SetValue(item, tv);
                                                patched++;
                                            }
                                        }
                                    }
                                }
                            }
                        }
                        if (patched > 0)
                            Log.LogInfo("Patched CL_LocalizationManager textGroups: " + patched + " lines.");
                    }
                }

                FieldInfo annField = AccessTools.Field(curLoc.GetType(), "announcements");
                if (annField != null)
                {
                    var annDict = annField.GetValue(curLoc) as IDictionary<string, string>;
                    Dictionary<string, string> annTrans;
                    if (annDict != null && LocGroupMap.TryGetValue("announcements", out annTrans))
                    {
                        int ap = 0;
                        foreach (string k in annDict.Keys.ToList())
                        {
                            string tv;
                            if (annTrans.TryGetValue(k, out tv))
                            {
                                annDict[k] = tv;
                                ap++;
                            }
                        }
                        if (ap > 0)
                            Log.LogInfo("Patched CL_LocalizationManager announcements dict: " + ap + " lines.");
                    }
                }
            }
            catch (Exception ex)
            {
                Log.LogWarning("PatchLocalizationInstance warning: " + ex.Message);
            }
        }

        public static void PatchLoadedScriptableAssets()
        {
            if (!TranslationEnabled) return;
            try
            {
                // ONLY patch pure display description/flavor fields!
                // NEVER mutate regionName / subregionName / gamemodeName / capsuleName / title / diskName / unlockTitle
                // because WorldLoader.GetTransitionLevels, CL_SaveManager, and MPGameModeManager use them as internal logic keys!
                PatchFieldOnAll<Perk>("description", "flavorText");
                PatchFieldOnAll<FacilityUpgrade>("description", "unlockDesc");
                PatchFieldOnAll<Trinket>("description", "flavorText");
                // Do NOT mutate M_Gamemode.newGameText in-place (default is "Play", read by multiplayer mod before UI finishes setup)
                PatchFieldOnAll<M_Gamemode>("introText", "modeDescription", "unlockHint");
                PatchFieldOnAll<M_Region>("introText");
                PatchFieldOnAll<M_Subregion>("introText");
                PatchFieldOnAll<ProgressionUnlock>("unlockDescription", "unlockLogDescription", "unlockHint");
                PatchFieldOnAll<OS_Tooltip>("tip");
                PatchFieldOnAll<ENV_PopupAd_Template>("description");

                var tipLists = Resources.FindObjectsOfTypeAll<TipList>();
                if (tipLists != null)
                {
                    foreach (var tl in tipLists)
                    {
                        if (tl == null) continue;
                        int id = tl.GetInstanceID();
                        if (PatchedAssetIds.Contains(id)) continue;
                        PatchedAssetIds.Add(id);
                        if (tl.tips != null)
                        {
                            for (int i = 0; i < tl.tips.Count; i++)
                            {
                                string orig = tl.tips[i];
                                string tr = TranslateText(orig, false);
                                if (tr != orig) tl.tips[i] = tr;
                            }
                        }
                    }
                }
            }
            catch (Exception ex)
            {
                Log.LogWarning("PatchLoadedScriptableAssets warning: " + ex.Message);
            }
        }

        private static void PatchFieldOnAll<T>(params string[] fieldNames) where T : UnityEngine.Object
        {
            var objs = Resources.FindObjectsOfTypeAll<T>();
            if (objs == null || objs.Length == 0) return;

            FieldInfo[] fields = new FieldInfo[fieldNames.Length];
            for (int i = 0; i < fieldNames.Length; i++)
                fields[i] = AccessTools.Field(typeof(T), fieldNames[i]);

            foreach (var o in objs)
            {
                if (o == null) continue;
                int id = o.GetInstanceID();
                if (PatchedAssetIds.Contains(id)) continue;
                PatchedAssetIds.Add(id);

                foreach (var f in fields)
                {
                    if (f == null || f.FieldType != typeof(string)) continue;
                    string orig = f.GetValue(o) as string;
                    if (string.IsNullOrEmpty(orig)) continue;
                    string tr = TranslateText(orig, false);
                    if (tr != orig) f.SetValue(o, tr);
                }
            }
        }

        public static void PatchActiveSceneTexts()
        {
            if (!TranslationEnabled) return;
            try
            {
                var tmps = Resources.FindObjectsOfTypeAll<TMP_Text>();
                if (tmps != null)
                {
                    foreach (var t in tmps)
                    {
                        if (t == null || !t.gameObject.scene.IsValid()) continue;
                        string cur = t.text;
                        if (string.IsNullOrEmpty(cur)) continue;
                        if (ShouldSkipTextComponent(t, cur)) continue;
                        if (ContainsCjk(cur) && !HasAsciiLetter(cur)) continue;
                        string tr = TranslateText(cur, true);
                        if (tr != cur)
                        {
                            _inTranslate = true;
                            try { t.text = tr; } finally { _inTranslate = false; }
                        }
                    }
                }

                var legs = Resources.FindObjectsOfTypeAll<Text>();
                if (legs != null)
                {
                    foreach (var t in legs)
                    {
                        if (t == null || !t.gameObject.scene.IsValid()) continue;
                        if (ShouldSkipLegacyText(t)) continue;
                        string cur = t.text;
                        if (string.IsNullOrEmpty(cur)) continue;
                        if (ContainsCjk(cur) && !HasAsciiLetter(cur)) continue;
                        string tr = TranslateText(cur, true);
                        if (tr != cur)
                        {
                            if (CjkLegacyFont != null) t.font = CjkLegacyFont;
                            _inTranslate = true;
                            try { t.text = tr; } finally { _inTranslate = false; }
                        }
                    }
                }

                var drops = Resources.FindObjectsOfTypeAll<TMP_Dropdown>();
                if (drops != null)
                {
                    foreach (var dd in drops)
                    {
                        if (dd == null || !dd.gameObject.scene.IsValid() || dd.options == null) continue;
                        bool changed = false;
                        for (int i = 0; i < dd.options.Count; i++)
                        {
                            var opt = dd.options[i];
                            if (opt == null || string.IsNullOrEmpty(opt.text)) continue;
                            if (ContainsCjk(opt.text) && !HasAsciiLetter(opt.text)) continue;
                            string tr = TranslateText(opt.text, false);
                            if (tr != opt.text)
                            {
                                opt.text = tr;
                                changed = true;
                            }
                        }
                        if (changed) dd.RefreshShownValue();
                    }
                }
            }
            catch (Exception ex)
            {
                Log.LogWarning("PatchActiveSceneTexts warning: " + ex.Message);
            }
        }

        private static bool TryApplyRegexRules(string core, out string replaced)
        {
            replaced = core;
            if (core.Length > 2000) return false;
            for (int i = 0; i < RegexRules.Count; i++)
            {
                var rule = RegexRules[i];
                if (rule == null || rule.compiled == null) continue;
                try
                {
                    var m = rule.compiled.Match(core);
                    if (m.Success)
                    {
                        string r = m.Result(rule.replacement);
                        // Rebuild full string if regex was unanchored, or use direct result if full match
                        string candidate = (m.Index == 0 && m.Length == core.Length)
                            ? r
                            : core.Substring(0, m.Index) + r + core.Substring(m.Index + m.Length);
                        if (candidate != core)
                        {
                            replaced = candidate;
                            return true;
                        }
                    }
                }
                catch (RegexMatchTimeoutException)
                {
                    // Skip slow regex on unusual input
                }
            }
            return false;
        }

        public static string TranslateText(string input, bool recordMissing)
        {
            if (!TranslationEnabled || _inTranslate || string.IsNullOrEmpty(input))
                return input;

            string cached;
            if (HitCache.TryGetValue(input, out cached))
                return cached;
            if (MissCache.Contains(input))
                return input;

            bool hasCjk = ContainsCjk(input);
            if (hasCjk && !HasAsciiLetter(input))
            {
                CacheMiss(input);
                return input;
            }

            // Preserve leading/trailing whitespace
            int start = 0;
            int end = input.Length - 1;
            while (start <= end && char.IsWhiteSpace(input[start])) start++;
            while (end >= start && char.IsWhiteSpace(input[end])) end--;
            if (start > end)
            {
                CacheMiss(input);
                return input;
            }

            string lead = start > 0 ? input.Substring(0, start) : "";
            string trail = end < input.Length - 1 ? input.Substring(end + 1) : "";
            string core = NormalizeNewlines(input.Substring(start, end - start + 1));

            // If string already has CJK + ASCII (e.g. "Hired into 小明's game - 2/4" or "小明\nScore: 42"),
            // try full dynamic regex first, then fall through to line-by-line fallback if multi-line
            if (hasCjk)
            {
                string regMixed;
                if (TryApplyRegexRules(core, out regMixed))
                {
                    string full = lead + regMixed + trail;
                    CacheHit(input, full);
                    return full;
                }
                if (core.IndexOf('\n') >= 0)
                {
                    string[] lines = core.Split('\n');
                    bool anyChanged = false;
                    for (int i = 0; i < lines.Length; i++)
                    {
                        string ln = lines[i];
                        if (string.IsNullOrWhiteSpace(ln) || !HasAsciiLetter(ln)) continue;
                        string lnTr = TranslateSingleLineNoLog(ln);
                        if (lnTr != ln)
                        {
                            lines[i] = lnTr;
                            anyChanged = true;
                        }
                    }
                    if (anyChanged)
                    {
                        string full = lead + string.Join("\n", lines) + trail;
                        CacheHit(input, full);
                        return full;
                    }
                }
                CacheMiss(input);
                return input;
            }

            if (!HasAsciiLetter(core) || FastSkipRe.IsMatch(core))
            {
                CacheMiss(input);
                return input;
            }

            string result;
            // 1. Exact lookup
            if (ExactMap.TryGetValue(core, out result))
            {
                string full = lead + result + trail;
                CacheHit(input, full);
                return full;
            }

            // 2. Case-insensitive lookup
            if (LowerMap.TryGetValue(core, out result))
            {
                string full = lead + result + trail;
                CacheHit(input, full);
                return full;
            }

            // 3. Outer rich-text tag unwrap
            string prefixTags, inner, suffixTags;
            if (TryUnwrapOuterTags(core, out prefixTags, out inner, out suffixTags))
            {
                string innerNorm = inner.Trim();
                if (ExactMap.TryGetValue(innerNorm, out result) || LowerMap.TryGetValue(innerNorm, out result))
                {
                    string full = lead + prefixTags + result + suffixTags + trail;
                    CacheHit(input, full);
                    return full;
                }
            }

            // 4. Regex dynamic rules
            string regOut;
            if (TryApplyRegexRules(core, out regOut))
            {
                string full = lead + regOut + trail;
                CacheHit(input, full);
                return full;
            }

            // 5. Line-by-line fallback for multi-line UI blocks
            if (core.IndexOf('\n') >= 0)
            {
                string[] lines = core.Split('\n');
                bool anyChanged = false;
                for (int i = 0; i < lines.Length; i++)
                {
                    string ln = lines[i];
                    if (string.IsNullOrWhiteSpace(ln) || !HasAsciiLetter(ln)) continue;
                    string lnTr = TranslateSingleLineNoLog(ln);
                    if (lnTr != ln)
                    {
                        lines[i] = lnTr;
                        anyChanged = true;
                    }
                }
                if (anyChanged)
                {
                    string full = lead + string.Join("\n", lines) + trail;
                    CacheHit(input, full);
                    return full;
                }
            }

            CacheMiss(input);
            if (recordMissing && dumpUntranslated)
                RecordUntranslated(core);

            return input;
        }

        private static void CacheHit(string key, string val)
        {
            if (HitCache.Count >= 8192)
                HitCache.Clear();
            HitCache[key] = val;
        }

        private static void CacheMiss(string key)
        {
            if (MissCache.Count >= 8192)
                MissCache.Clear();
            MissCache.Add(key);
        }

        private static string TranslateSingleLineNoLog(string line)
        {
            int s = 0, e = line.Length - 1;
            while (s <= e && char.IsWhiteSpace(line[s])) s++;
            while (e >= s && char.IsWhiteSpace(line[e])) e--;
            if (s > e) return line;
            string l = line.Substring(0, s);
            string r = line.Substring(e + 1);
            string c = line.Substring(s, e - s + 1);
            if (ContainsCjk(c))
            {
                string mixedRep;
                if (TryApplyRegexRules(c, out mixedRep)) return l + mixedRep + r;
                return line;
            }
            string res;
            if (ExactMap.TryGetValue(c, out res) || LowerMap.TryGetValue(c, out res))
                return l + res + r;

            string pt, inn, st;
            if (TryUnwrapOuterTags(c, out pt, out inn, out st))
            {
                string inTrim = inn.Trim();
                if (ExactMap.TryGetValue(inTrim, out res) || LowerMap.TryGetValue(inTrim, out res))
                    return l + pt + res + st + r;
            }

            string rep;
            if (TryApplyRegexRules(c, out rep))
                return l + rep + r;
            return line;
        }

        private static readonly Regex OuterTagOpenRe = new Regex(@"^((?:<[a-zA-Z][^>]*>)+)", RegexOptions.Compiled);
        private static readonly Regex OuterTagCloseRe = new Regex(@"((?:</[a-zA-Z][^>]*>)+)$", RegexOptions.Compiled);

        private static bool TryUnwrapOuterTags(string text, out string prefix, out string inner, out string suffix)
        {
            prefix = "";
            suffix = "";
            inner = text;
            if (text.Length < 4 || text[0] != '<') return false;
            var m1 = OuterTagOpenRe.Match(text);
            if (!m1.Success) return false;
            prefix = m1.Groups[1].Value;
            string rest = text.Substring(prefix.Length);
            var m2 = OuterTagCloseRe.Match(rest);
            if (m2.Success)
            {
                suffix = m2.Groups[1].Value;
                inner = rest.Substring(0, rest.Length - suffix.Length);
            }
            else
            {
                inner = rest;
            }
            return inner.Length > 0 && inner != text;
        }

        private static void RecordUntranslated(string text)
        {
            if (text.Length < 2 || text.Length > 400) return;
            if (FastSkipRe.IsMatch(text)) return;
            lock (UntranslatedLock)
            {
                if (UntranslatedSeen.Count < 3000 && UntranslatedSeen.Add(text))
                {
                    untranslatedDirty = true;
                }
            }
        }

        private static void FlushUntranslatedLog()
        {
            try
            {
                string logPath = Path.Combine(PluginDir, "untranslated.log");
                List<string> snapshot;
                lock (UntranslatedLock)
                {
                    snapshot = UntranslatedSeen.OrderBy(x => x, StringComparer.Ordinal).ToList();
                    untranslatedDirty = false;
                }
                File.WriteAllText(logPath, JsonConvert.SerializeObject(snapshot, Formatting.Indented), new UTF8Encoding(false));
            }
            catch { }
        }

        public static bool ContainsCjk(string s)
        {
            for (int i = 0; i < s.Length; i++)
            {
                char c = s[i];
                if (c >= '\u4E00' && c <= '\u9FFF') return true;
            }
            return false;
        }

        private static bool HasAsciiLetter(string s)
        {
            for (int i = 0; i < s.Length; i++)
            {
                char c = s[i];
                if ((c >= 'A' && c <= 'Z') || (c >= 'a' && c <= 'z')) return true;
            }
            return false;
        }

        private static string NormalizeNewlines(string s)
        {
            return s.IndexOf('\r') >= 0 ? s.Replace("\r\n", "\n").Replace("\r", "\n") : s;
        }

        public static string LookupLocalizationOverride(string groupId, string lineId)
        {
            if (!TranslationEnabled || string.IsNullOrEmpty(lineId)) return null;
            if (!string.IsNullOrEmpty(groupId))
            {
                Dictionary<string, string> g;
                if (LocGroupMap.TryGetValue(groupId, out g))
                {
                    string val;
                    if (g.TryGetValue(lineId, out val)) return val;
                }
                // Strict group isolation: never cross-match another group when groupId was explicitly specified
                return null;
            }
            string uniqueVal = null;
            foreach (var kv in LocGroupMap)
            {
                string val;
                if (kv.Value.TryGetValue(lineId, out val))
                {
                    if (uniqueVal != null && uniqueVal != val) return null; // Ambiguous key across groups
                    uniqueVal = val;
                }
            }
            return uniqueVal;
        }

        public static bool ShouldSkipTextComponent(TMP_Text t, string incomingText = null)
        {
            if (t == null) return true;
            // 1. Never tamper with editable input field text (includeInactive=true covers hidden tabs/panels)
            var inp = t.GetComponentInParent<TMP_InputField>(true);
            if (inp != null && inp.textComponent == t) return true;
            // 2. Preserve "Play" label inside Gamemode_Info_Screen until MP mod creates Multi Play button
            if (t.transform.parent != null && t.transform.parent.name == "Play")
            {
                var panel = t.GetComponentInParent<UI_GamemodeScreen_Panel>(true);
                if (panel != null && panel.transform.Find("Pages/Gamemode_Info_Screen/Tab Selection Hor/Multi Play") == null &&
                    panel.transform.Find("Pages/Gamemode_NewGame_Screen/Tab Selection Hor/Multi Play") == null)
                {
                    string candidate = incomingText != null ? incomingText : t.text;
                    if (candidate == "Play") return true;
                }
            }
            return false;
        }

        public static bool ShouldSkipLegacyText(Text t)
        {
            if (t == null) return true;
            var inp = t.GetComponentInParent<InputField>(true);
            if (inp != null && inp.textComponent == t) return true;
            return false;
        }

        public static class Patches
        {
            public static void Prefix_TMP_SetText(TMP_Text __instance, ref string __0)
            {
                if (!TranslationEnabled || string.IsNullOrEmpty(__0)) return;
                if (__instance != null)
                {
                    EnsureFontFallback(__instance.font);
                    if (ShouldSkipTextComponent(__instance, __0)) return;
                }
                string tr = TranslateText(__0, true);
                if (tr != __0)
                {
                    if (tr.IndexOf("<font=", StringComparison.OrdinalIgnoreCase) >= 0)
                        InjectFontsIntoAllLoadedTMPFonts();
                    __0 = tr;
                }
            }

            public static void Postfix_TMP_OnEnable(TMP_Text __instance)
            {
                if (!TranslationEnabled || __instance == null) return;
                EnsureFontFallback(__instance.font);
                string cur = __instance.text;
                if (string.IsNullOrEmpty(cur)) return;
                if (ShouldSkipTextComponent(__instance, cur)) return;
                if (ContainsCjk(cur) && !HasAsciiLetter(cur)) return;
                string tr = TranslateText(cur, true);
                if (tr != cur)
                {
                    if (tr.IndexOf("<font=", StringComparison.OrdinalIgnoreCase) >= 0)
                        InjectFontsIntoAllLoadedTMPFonts();
                    _inTranslate = true;
                    try { __instance.text = tr; } finally { _inTranslate = false; }
                }
            }

            public static void Postfix_HandItem_Note_Initialize(HandItem_Note __instance)
            {
                if (!TranslationEnabled || __instance == null || __instance.text == null) return;
                try
                {
                    var t = __instance.text;
                    EnsureFontFallback(t.font);
                    t.enableAutoSizing = true;
                    if (t.fontSizeMax < 12f)
                        t.fontSizeMax = 16f;
                    if (t.fontSizeMin > 8f || t.fontSizeMin <= 0f)
                        t.fontSizeMin = 8f;
                }
                catch { }
            }

            public static void Postfix_App_DocumentReader_UpdatePageData(App_DocumentReader __instance)
            {
                if (!TranslationEnabled || __instance == null || __instance.text == null) return;
                try
                {
                    var t = __instance.text;
                    EnsureFontFallback(t.font);
                    if (!t.enableAutoSizing)
                    {
                        float maxSz = t.fontSize > 0f ? t.fontSize : 16f;
                        t.fontSizeMax = maxSz;
                        t.fontSizeMin = Math.Min(9f, maxSz);
                        t.enableAutoSizing = true;
                    }
                }
                catch { }
            }

            public static void Postfix_GamemodeScreen_Init(UI_GamemodeScreen __instance)
            {
                if (!TranslationEnabled || __instance == null) return;
                try
                {
                    var tmps = __instance.GetComponentsInChildren<TMP_Text>(false);
                    if (tmps == null) return;
                    foreach (var t in tmps)
                    {
                        if (t == null) continue;
                        string cur = t.text;
                        if (string.IsNullOrEmpty(cur)) continue;
                        if (ShouldSkipTextComponent(t, cur)) continue;
                        if (ContainsCjk(cur) && !HasAsciiLetter(cur)) continue;
                        string tr = TranslateText(cur, false);
                        if (tr != cur)
                        {
                            _inTranslate = true;
                            try { t.text = tr; } finally { _inTranslate = false; }
                        }
                    }
                }
                catch { }
            }

            public static void Prefix_TAnim_SetText(ref string __0)
            {
                if (!TranslationEnabled || string.IsNullOrEmpty(__0)) return;
                __0 = TranslateText(__0, true);
            }

            public static void Prefix_LegacyText_SetText(Text __instance, ref string __0)
            {
                if (!TranslationEnabled || string.IsNullOrEmpty(__0)) return;
                if (__instance != null && ShouldSkipLegacyText(__instance)) return;
                string tr = TranslateText(__0, true);
                if (tr != __0)
                {
                    if (__instance != null && CjkLegacyFont != null)
                        __instance.font = CjkLegacyFont;
                    __0 = tr;
                }
            }

            public static void Postfix_LegacyText_OnEnable(Text __instance)
            {
                if (!TranslationEnabled || __instance == null) return;
                if (ShouldSkipLegacyText(__instance)) return;
                string cur = __instance.text;
                if (string.IsNullOrEmpty(cur)) return;
                if (ContainsCjk(cur) && !HasAsciiLetter(cur)) return;
                string tr = TranslateText(cur, true);
                if (tr != cur)
                {
                    if (CjkLegacyFont != null) __instance.font = CjkLegacyFont;
                    _inTranslate = true;
                    try { __instance.text = tr; } finally { _inTranslate = false; }
                }
            }

            public static void Postfix_OS_File_Initialize(OS_File __instance)
            {
                if (!TranslationEnabled || __instance == null || __instance.nameText == null) return;
                try
                {
                    string rawName = !string.IsNullOrEmpty(__instance.itemName) ? __instance.itemName : __instance.nameText.text;
                    if (string.IsNullOrEmpty(rawName) || (ContainsCjk(rawName) && !HasAsciiLetter(rawName))) return;
                    string tr = TranslateText(rawName, false);
                    if (tr != rawName)
                    {
                        if (__instance.nameText.textComponent != null && CjkLegacyFont != null)
                        {
                            __instance.nameText.textComponent.font = CjkLegacyFont;
                        }
                        _inTranslate = true;
                        try
                        {
                            __instance.nameText.SetTextWithoutNotify(tr);
                            __instance.ResetBackerWidth();
                        }
                        finally { _inTranslate = false; }
                    }
                }
                catch { }
            }

            public static void Postfix_TextAsset_GetText(TextAsset __instance, ref string __result)
            {
                if (!TranslationEnabled || __instance == null || LoreDocMap.Count == 0) return;
                string name = __instance.name;
                string tr;
                if (!string.IsNullOrEmpty(name) && LoreDocMap.TryGetValue(name, out tr))
                {
                    __result = tr;
                }
            }

            public static void Postfix_LoadLocalization(CL_LocalizationManager __instance)
            {
                PatchLocalizationInstance(__instance);
            }

            public static void Postfix_GetLocalization2(string groupid, string lineid, ref string __result)
            {
                if (!TranslationEnabled) return;
                string ov = LookupLocalizationOverride(groupid, lineid);
                if (!string.IsNullOrEmpty(ov))
                {
                    __result = ov;
                }
                else if (!string.IsNullOrEmpty(__result))
                {
                    __result = TranslateText(__result, true);
                }
            }

            public static void Postfix_GetLocalization1(string combinedString, ref string __result)
            {
                if (!TranslationEnabled || string.IsNullOrEmpty(__result)) return;
                if (!string.IsNullOrEmpty(combinedString) && combinedString.IndexOf(':') > 0)
                {
                    int idx = combinedString.IndexOf(':');
                    string g = combinedString.Substring(0, idx);
                    string l = combinedString.Substring(idx + 1);
                    string ov = LookupLocalizationOverride(g, l);
                    if (!string.IsNullOrEmpty(ov))
                    {
                        __result = ov;
                        return;
                    }
                }
                __result = TranslateText(__result, true);
            }

            public static void Postfix_AssetManager_Init()
            {
                InjectFontsIntoAllLoadedTMPFonts();
                PatchLoadedScriptableAssets();
            }

            public static void Prefix_SingleString(ref string __0)
            {
                if (!TranslationEnabled || string.IsNullOrEmpty(__0)) return;
                __0 = TranslateText(__0, true);
            }

            public static void Prefix_ProgressionPopup_UpdateInfo(ref string __1, ref string __2)
            {
                if (!TranslationEnabled) return;
                if (!string.IsNullOrEmpty(__1)) __1 = TranslateText(__1, false);
                if (!string.IsNullOrEmpty(__2)) __2 = TranslateText(__2, false);
            }

            public static void Postfix_Perk_GetTitle(Perk __instance, ref string __result)
            {
                if (!TranslationEnabled || string.IsNullOrEmpty(__result)) return;
                string s = __result;
                s = s.Replace("<color=#FF8AFF>Trinket\n", "<color=#FF8AFF>饰品\n");
                s = s.Replace("<color=#808080>Binding\n", "<color=#808080>束缚\n");
                if (__instance != null && !string.IsNullOrEmpty(__instance.title))
                {
                    string cn = TranslateText(__instance.title, false);
                    if (!string.IsNullOrEmpty(cn) && cn != __instance.title)
                    {
                        s = s.Replace(__instance.title, cn);
                    }
                }
                __result = s;
            }

            public static void Postfix_Trinket_GetDescription(Trinket __instance, ref string __result)
            {
                if (!TranslationEnabled || string.IsNullOrEmpty(__result)) return;
                string s = __result;
                s = s.Replace("<color=grey>Trinket:</color>", "<color=grey>饰品：</color>");
                s = s.Replace("<color=grey>Binding:</color>", "<color=grey>束缚：</color>");
                s = s.Replace("<color=grey>Locked Trinket: </color>", "<color=grey>未解锁饰品：</color>");
                s = s.Replace("<color=grey>Locked Binding: </color>", "<color=grey>未解锁束缚：</color>");
                s = s.Replace("<color=grey>Unlock Requirement: ", "<color=grey>解锁条件：");

                if (__instance != null && !string.IsNullOrEmpty(__instance.title))
                {
                    string cnTitle = TranslateText(__instance.title, false);
                    if (!string.IsNullOrEmpty(cnTitle) && cnTitle != __instance.title)
                    {
                        s = s.Replace("<shimmer s=0.1>" + __instance.title + "</shimmer>", "<shimmer s=0.1>" + cnTitle + "</shimmer>");
                    }
                }

                const string reqTag = "<color=grey>解锁条件：";
                int rIdx = s.IndexOf(reqTag, StringComparison.Ordinal);
                if (rIdx >= 0)
                {
                    int valStart = rIdx + reqTag.Length;
                    int endTag = s.IndexOf("</color>", valStart, StringComparison.Ordinal);
                    if (endTag > valStart)
                    {
                        string reqBody = s.Substring(valStart, endTag - valStart);
                        int parenIdx = reqBody.LastIndexOf(" (", StringComparison.Ordinal);
                        string mainReq = parenIdx > 0 ? reqBody.Substring(0, parenIdx) : reqBody;
                        string suffix = parenIdx > 0 ? reqBody.Substring(parenIdx) : "";
                        string cnReq = TranslateText(mainReq.Trim(), false);
                        if (!string.IsNullOrEmpty(cnReq) && cnReq != mainReq.Trim())
                        {
                            s = s.Substring(0, valStart) + cnReq + suffix + s.Substring(endTag);
                        }
                    }
                }

                __result = s;
            }
        }
    }
}
