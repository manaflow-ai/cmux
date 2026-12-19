// Test fixture: a Mac daemon's `sidebar.get` and `workspace list` replies, captured read-only on
// 2026-12-19 at one document revision (the same before and after the list) with ids and names renamed
// (MacPinnedParityTests). The Pinned band holds pinned groups (one from another room) whose members are
// closed or live, closed band rows, and two members pinned inside groups of the machine section: the
// state an iPhone listed wrong Pinned rows for.

extension MacPinnedCapture {
    static let pinnedGroupsAndGroupPins = MacPinnedCapture(
        registryID: "reg0",
        /// `sidebar.get` sections, in the reply's order.
        sections: #"[{"id":"sec_top"},{"id":"sec_pinned"},{"id":"sec_m_reg0"},{"id":"sec_m_reg1"},{"id":"sec_m_reg2"},{"id":"sec_m_reg3"},{"id":"sec_m_reg4"},{"id":"sec_m_reg5"},{"id":"sec_recents"},{"id":"sec_bottom"}]"#,
        /// `sidebar.get` items (workspace and group items, the fields the phone reads), one per line.
        items: #"""
{"id":"itm_0","section":"sec_pinned","order":"W","body":{"type":"workspace","ref":{"session_id":"reg0","workspace_id":"ws_0"}}}
{"id":"itm_1","section":"sec_pinned","order":"WV","body":{"type":"workspace","ref":{"session_id":"reg0","workspace_id":"ws_1"}}}
{"id":"itm_2","section":"sec_pinned","order":"WW","body":{"type":"workspace","ref":{"session_id":"reg0","workspace_id":"ws_2"}}}
{"id":"itm_3","section":"sec_pinned","order":"X","body":{"type":"workspace","ref":{"session_id":"reg0","workspace_id":"ws_3"}}}
{"id":"itm_4","section":"sec_pinned","order":"YV8","body":{"type":"workspace","ref":{"session_id":"reg0","workspace_id":"ws_4"}}}
{"id":"itm_5","section":"sec_pinned","order":"YVG","body":{"type":"workspace","ref":{"session_id":"reg0","workspace_id":"ws_5"}}}
{"id":"itm_6","section":"sec_pinned","order":"YVH","body":{"type":"group","name":"G0","collapsed":false}}
{"id":"itm_7","section":"sec_pinned","order":"V","body":{"type":"workspace","ref":{"session_id":"reg0","workspace_id":"ws_6"}},"parent":"itm_6"}
{"id":"itm_8","section":"sec_pinned","order":"YW","body":{"type":"group","name":"G1","collapsed":false}}
{"id":"itm_9","section":"sec_pinned","order":"V","body":{"type":"workspace","ref":{"session_id":"reg0","workspace_id":"ws_7"}},"parent":"itm_8"}
{"id":"itm_10","section":"sec_pinned","order":"W","body":{"type":"workspace","ref":{"session_id":"reg0","workspace_id":"ws_8"}},"parent":"itm_8"}
{"id":"itm_11","section":"sec_pinned","order":"Z","body":{"type":"group","name":"G0","collapsed":false}}
{"id":"itm_12","section":"sec_pinned","order":"V","body":{"type":"workspace","ref":{"session_id":"reg0","workspace_id":"ws_9"}},"parent":"itm_11"}
{"id":"itm_13","section":"sec_pinned","order":"VV","body":{"type":"workspace","ref":{"session_id":"reg0","workspace_id":"ws_10"}},"parent":"itm_11"}
{"id":"itm_14","section":"sec_pinned","order":"VVV","body":{"type":"workspace","ref":{"session_id":"reg0","workspace_id":"ws_11"}},"parent":"itm_11"}
{"id":"itm_15","section":"sec_pinned","order":"VW","body":{"type":"workspace","ref":{"session_id":"reg0","workspace_id":"ws_12"}},"parent":"itm_11"}
{"id":"itm_16","section":"sec_pinned","order":"W","body":{"type":"workspace","ref":{"session_id":"reg0","workspace_id":"ws_13"}},"parent":"itm_11"}
{"id":"itm_17","section":"sec_pinned","order":"X","body":{"type":"workspace","ref":{"session_id":"reg0","workspace_id":"ws_14"}},"parent":"itm_11"}
{"id":"itm_18","section":"sec_pinned","order":"b","body":{"type":"workspace","ref":{"session_id":"reg0","workspace_id":"ws_15"}}}
{"id":"itm_19","section":"sec_pinned","order":"c","body":{"type":"workspace","ref":{"session_id":"reg0","workspace_id":"ws_16"}}}
{"id":"itm_20","section":"sec_pinned","order":"e","body":{"type":"group","name":"G2","collapsed":false}}
{"id":"itm_21","section":"sec_pinned","order":"G","body":{"type":"workspace","ref":{"session_id":"reg0","workspace_id":"ws_17"}},"parent":"itm_20","extra":{"pinned":true}}
{"id":"itm_22","section":"sec_pinned","order":"G00000000000000002","body":{"type":"workspace","ref":{"session_id":"reg0","workspace_id":"ws_18"}},"parent":"itm_20"}
{"id":"itm_23","section":"sec_pinned","order":"G00000000000000004","body":{"type":"workspace","ref":{"session_id":"reg0","workspace_id":"ws_19"}},"parent":"itm_20"}
{"id":"itm_24","section":"sec_pinned","order":"G00000000000000008","body":{"type":"workspace","ref":{"session_id":"reg0","workspace_id":"ws_20"}},"parent":"itm_20"}
{"id":"itm_25","section":"sec_pinned","order":"G0000000000000000W","body":{"type":"workspace","ref":{"session_id":"reg0","workspace_id":"ws_21"}},"parent":"itm_20"}
{"id":"itm_26","section":"sec_pinned","order":"G0000000000000000W08","body":{"type":"workspace","ref":{"session_id":"reg0","workspace_id":"ws_22"}},"parent":"itm_20"}
{"id":"itm_27","section":"sec_pinned","order":"G0000000000000000W0G","body":{"type":"workspace","ref":{"session_id":"reg0","workspace_id":"ws_23"}},"parent":"itm_20"}
{"id":"itm_28","section":"sec_pinned","order":"G0000000000000000W1","body":{"type":"workspace","ref":{"session_id":"reg0","workspace_id":"ws_24"}},"parent":"itm_20"}
{"id":"itm_29","section":"sec_pinned","order":"G0000000000000001","body":{"type":"workspace","ref":{"session_id":"reg0","workspace_id":"ws_25"}},"parent":"itm_20"}
{"id":"itm_30","section":"sec_pinned","order":"G0000000000000008","body":{"type":"workspace","ref":{"session_id":"reg0","workspace_id":"ws_26"}},"parent":"itm_20"}
{"id":"itm_31","section":"sec_pinned","order":"G000000000000000G","body":{"type":"workspace","ref":{"session_id":"reg0","workspace_id":"ws_27"}},"parent":"itm_20"}
{"id":"itm_32","section":"sec_pinned","order":"G00000000000000V","body":{"type":"workspace","ref":{"session_id":"reg0","workspace_id":"ws_28"}},"parent":"itm_20"}
{"id":"itm_33","section":"sec_pinned","order":"G000000000008","body":{"type":"workspace","ref":{"session_id":"reg0","workspace_id":"ws_29"}},"parent":"itm_20"}
{"id":"itm_34","section":"sec_pinned","order":"G00000000008","body":{"type":"workspace","ref":{"session_id":"reg0","workspace_id":"ws_30"}},"parent":"itm_20"}
{"id":"itm_35","section":"sec_pinned","order":"G0000000000V","body":{"type":"workspace","ref":{"session_id":"reg0","workspace_id":"ws_31"}},"parent":"itm_20"}
{"id":"itm_36","section":"sec_pinned","order":"G0000008","body":{"type":"workspace","ref":{"session_id":"reg0","workspace_id":"ws_32"}},"parent":"itm_20"}
{"id":"itm_37","section":"sec_pinned","order":"G000000G","body":{"type":"workspace","ref":{"session_id":"reg0","workspace_id":"ws_33"}},"parent":"itm_20"}
{"id":"itm_38","section":"sec_pinned","order":"G000000V","body":{"type":"workspace","ref":{"session_id":"reg0","workspace_id":"ws_34"}},"parent":"itm_20"}
{"id":"itm_39","section":"sec_pinned","order":"G000001","body":{"type":"workspace","ref":{"session_id":"reg0","workspace_id":"ws_35"}},"parent":"itm_20"}
{"id":"itm_40","section":"sec_pinned","order":"G000002","body":{"type":"workspace","ref":{"session_id":"reg0","workspace_id":"ws_36"}},"parent":"itm_20"}
{"id":"itm_41","section":"sec_pinned","order":"G000004","body":{"type":"workspace","ref":{"session_id":"reg0","workspace_id":"ws_37"}},"parent":"itm_20"}
{"id":"itm_42","section":"sec_pinned","order":"G000008","body":{"type":"workspace","ref":{"session_id":"reg0","workspace_id":"ws_38"}},"parent":"itm_20"}
{"id":"itm_43","section":"sec_pinned","order":"G00000G","body":{"type":"workspace","ref":{"session_id":"reg0","workspace_id":"ws_39"}},"parent":"itm_20"}
{"id":"itm_44","section":"sec_pinned","order":"G00000V","body":{"type":"workspace","ref":{"session_id":"reg0","workspace_id":"ws_40"}},"parent":"itm_20"}
{"id":"itm_45","section":"sec_pinned","order":"G00001","body":{"type":"workspace","ref":{"session_id":"reg0","workspace_id":"ws_41"}},"parent":"itm_20"}
{"id":"itm_46","section":"sec_pinned","order":"G00002","body":{"type":"workspace","ref":{"session_id":"reg0","workspace_id":"ws_42"}},"parent":"itm_20"}
{"id":"itm_47","section":"sec_pinned","order":"G00004","body":{"type":"workspace","ref":{"session_id":"reg0","workspace_id":"ws_43"}},"parent":"itm_20"}
{"id":"itm_48","section":"sec_pinned","order":"G00008","body":{"type":"workspace","ref":{"session_id":"reg0","workspace_id":"ws_44"}},"parent":"itm_20"}
{"id":"itm_49","section":"sec_pinned","order":"G0000G","body":{"type":"workspace","ref":{"session_id":"reg0","workspace_id":"ws_45"}},"parent":"itm_20"}
{"id":"itm_50","section":"sec_pinned","order":"G0000V","body":{"type":"workspace","ref":{"session_id":"reg0","workspace_id":"ws_46"}},"parent":"itm_20"}
{"id":"itm_51","section":"sec_pinned","order":"G0001","body":{"type":"workspace","ref":{"session_id":"reg0","workspace_id":"ws_47"}},"parent":"itm_20"}
{"id":"itm_52","section":"sec_pinned","order":"G000G","body":{"type":"workspace","ref":{"session_id":"reg0","workspace_id":"ws_48"}},"parent":"itm_20"}
{"id":"itm_53","section":"sec_pinned","order":"G001","body":{"type":"workspace","ref":{"session_id":"reg0","workspace_id":"ws_49"}},"parent":"itm_20"}
{"id":"itm_54","section":"sec_pinned","order":"G004","body":{"type":"workspace","ref":{"session_id":"reg0","workspace_id":"ws_50"}},"parent":"itm_20"}
{"id":"itm_55","section":"sec_pinned","order":"GV","body":{"type":"workspace","ref":{"session_id":"reg0","workspace_id":"ws_51"}},"parent":"itm_20"}
{"id":"itm_56","section":"sec_pinned","order":"H","body":{"type":"workspace","ref":{"session_id":"reg0","workspace_id":"ws_52"}},"parent":"itm_20"}
{"id":"itm_57","section":"sec_pinned","order":"K","body":{"type":"workspace","ref":{"session_id":"reg0","workspace_id":"ws_53"}},"parent":"itm_20"}
{"id":"itm_58","section":"sec_m_reg0","order":"00000000000000000T","body":{"type":"workspace","ref":{"session_id":"reg0","workspace_id":"ws_54"}}}
{"id":"itm_59","section":"sec_m_reg0","order":"00000000000000000U","body":{"type":"group","name":"G3","collapsed":false}}
{"id":"itm_60","section":"sec_m_reg0","order":"V","body":{"type":"workspace","ref":{"session_id":"reg0","workspace_id":"ws_55"}},"parent":"itm_59","extra":{"pinned":true}}
{"id":"itm_61","section":"sec_m_reg0","order":"V00000000008","body":{"type":"workspace","ref":{"session_id":"reg0","workspace_id":"ws_56"}},"parent":"itm_59"}
{"id":"itm_62","section":"sec_m_reg0","order":"V0000000000G","body":{"type":"workspace","ref":{"session_id":"reg0","workspace_id":"ws_57"}},"parent":"itm_59"}
{"id":"itm_63","section":"sec_m_reg0","order":"V0000000000V","body":{"type":"workspace","ref":{"session_id":"reg0","workspace_id":"ws_58"}},"parent":"itm_59"}
{"id":"itm_64","section":"sec_m_reg0","order":"V0000000001","body":{"type":"workspace","ref":{"session_id":"reg0","workspace_id":"ws_59"}},"parent":"itm_59"}
{"id":"itm_65","section":"sec_m_reg0","order":"V0000000002","body":{"type":"workspace","ref":{"session_id":"reg0","workspace_id":"ws_60"}},"parent":"itm_59"}
{"id":"itm_66","section":"sec_m_reg0","order":"V0000000004","body":{"type":"workspace","ref":{"session_id":"reg0","workspace_id":"ws_61"}},"parent":"itm_59"}
{"id":"itm_67","section":"sec_m_reg0","order":"V0000000008","body":{"type":"workspace","ref":{"session_id":"reg0","workspace_id":"ws_62"}},"parent":"itm_59"}
{"id":"itm_68","section":"sec_m_reg0","order":"V000000000G","body":{"type":"workspace","ref":{"session_id":"reg0","workspace_id":"ws_63"}},"parent":"itm_59"}
{"id":"itm_69","section":"sec_m_reg0","order":"V000000000V","body":{"type":"workspace","ref":{"session_id":"reg0","workspace_id":"ws_64"}},"parent":"itm_59"}
{"id":"itm_70","section":"sec_m_reg0","order":"V000000001","body":{"type":"workspace","ref":{"session_id":"reg0","workspace_id":"ws_65"}},"parent":"itm_59"}
{"id":"itm_71","section":"sec_m_reg0","order":"V000000004","body":{"type":"workspace","ref":{"session_id":"reg0","workspace_id":"ws_66"}},"parent":"itm_59"}
{"id":"itm_72","section":"sec_m_reg0","order":"V000000008","body":{"type":"workspace","ref":{"session_id":"reg0","workspace_id":"ws_67"}},"parent":"itm_59"}
{"id":"itm_73","section":"sec_m_reg0","order":"V00000000G","body":{"type":"workspace","ref":{"session_id":"reg0","workspace_id":"ws_68"}},"parent":"itm_59"}
{"id":"itm_74","section":"sec_m_reg0","order":"V00000000V","body":{"type":"workspace","ref":{"session_id":"reg0","workspace_id":"ws_69"}},"parent":"itm_59"}
{"id":"itm_75","section":"sec_m_reg0","order":"V00000002","body":{"type":"workspace","ref":{"session_id":"reg0","workspace_id":"ws_70"}},"parent":"itm_59"}
{"id":"itm_76","section":"sec_m_reg0","order":"V00000004","body":{"type":"workspace","ref":{"session_id":"reg0","workspace_id":"ws_71"}},"parent":"itm_59"}
{"id":"itm_77","section":"sec_m_reg0","order":"V00000008","body":{"type":"workspace","ref":{"session_id":"reg0","workspace_id":"ws_72"}},"parent":"itm_59"}
{"id":"itm_78","section":"sec_m_reg0","order":"V0000000G","body":{"type":"workspace","ref":{"session_id":"reg0","workspace_id":"ws_73"}},"parent":"itm_59"}
{"id":"itm_79","section":"sec_m_reg0","order":"V0000002","body":{"type":"workspace","ref":{"session_id":"reg0","workspace_id":"ws_74"}},"parent":"itm_59"}
{"id":"itm_80","section":"sec_m_reg0","order":"V0000008","body":{"type":"workspace","ref":{"session_id":"reg0","workspace_id":"ws_75"}},"parent":"itm_59"}
{"id":"itm_81","section":"sec_m_reg0","order":"V000000G","body":{"type":"workspace","ref":{"session_id":"reg0","workspace_id":"ws_76"}},"parent":"itm_59"}
{"id":"itm_82","section":"sec_m_reg0","order":"V000000V","body":{"type":"workspace","ref":{"session_id":"reg0","workspace_id":"ws_77"}},"parent":"itm_59"}
{"id":"itm_83","section":"sec_m_reg0","order":"V000002","body":{"type":"workspace","ref":{"session_id":"reg0","workspace_id":"ws_78"}},"parent":"itm_59"}
{"id":"itm_84","section":"sec_m_reg0","order":"V00000G","body":{"type":"workspace","ref":{"session_id":"reg0","workspace_id":"ws_79"}},"parent":"itm_59"}
{"id":"itm_85","section":"sec_m_reg0","order":"V00000V","body":{"type":"workspace","ref":{"session_id":"reg0","workspace_id":"ws_80"}},"parent":"itm_59"}
{"id":"itm_86","section":"sec_m_reg0","order":"V00008","body":{"type":"workspace","ref":{"session_id":"reg0","workspace_id":"ws_81"}},"parent":"itm_59"}
{"id":"itm_87","section":"sec_m_reg0","order":"V0000G","body":{"type":"workspace","ref":{"session_id":"reg0","workspace_id":"ws_82"}},"parent":"itm_59"}
{"id":"itm_88","section":"sec_m_reg0","order":"V0000V","body":{"type":"workspace","ref":{"session_id":"reg0","workspace_id":"ws_83"}},"parent":"itm_59"}
{"id":"itm_89","section":"sec_m_reg0","order":"V0008","body":{"type":"workspace","ref":{"session_id":"reg0","workspace_id":"ws_84"}},"parent":"itm_59"}
{"id":"itm_90","section":"sec_m_reg0","order":"V000G","body":{"type":"workspace","ref":{"session_id":"reg0","workspace_id":"ws_85"}},"parent":"itm_59"}
{"id":"itm_91","section":"sec_m_reg0","order":"V000V","body":{"type":"workspace","ref":{"session_id":"reg0","workspace_id":"ws_86"}},"parent":"itm_59"}
{"id":"itm_92","section":"sec_m_reg0","order":"V008","body":{"type":"workspace","ref":{"session_id":"reg0","workspace_id":"ws_87"}},"parent":"itm_59"}
{"id":"itm_93","section":"sec_m_reg0","order":"V02","body":{"type":"workspace","ref":{"session_id":"reg0","workspace_id":"ws_88"}},"parent":"itm_59"}
{"id":"itm_94","section":"sec_m_reg0","order":"V0V","body":{"type":"workspace","ref":{"session_id":"reg0","workspace_id":"ws_89"}},"parent":"itm_59"}
{"id":"itm_95","section":"sec_m_reg0","order":"V8","body":{"type":"workspace","ref":{"session_id":"reg0","workspace_id":"ws_90"}},"parent":"itm_59"}
{"id":"itm_96","section":"sec_m_reg0","order":"V84","body":{"type":"workspace","ref":{"session_id":"reg0","workspace_id":"ws_91"}},"parent":"itm_59"}
{"id":"itm_97","section":"sec_m_reg0","order":"V88","body":{"type":"workspace","ref":{"session_id":"reg0","workspace_id":"ws_92"}},"parent":"itm_59"}
{"id":"itm_98","section":"sec_m_reg0","order":"V8G","body":{"type":"workspace","ref":{"session_id":"reg0","workspace_id":"ws_93"}},"parent":"itm_59"}
{"id":"itm_99","section":"sec_m_reg0","order":"V8V","body":{"type":"workspace","ref":{"session_id":"reg0","workspace_id":"ws_94"}},"parent":"itm_59"}
{"id":"itm_100","section":"sec_m_reg0","order":"00000000000000000X","body":{"type":"workspace","ref":{"session_id":"reg0","workspace_id":"ws_95"}}}
{"id":"itm_101","section":"sec_m_reg0","order":"000000000000000g","body":{"type":"group","name":"G4","collapsed":false}}
{"id":"itm_102","section":"sec_m_reg0","order":"0x","body":{"type":"workspace","ref":{"session_id":"reg0","workspace_id":"ws_96"}},"parent":"itm_101"}
{"id":"itm_103","section":"sec_m_reg0","order":"a","body":{"type":"workspace","ref":{"session_id":"reg0","workspace_id":"ws_97"}},"parent":"itm_101"}
{"id":"itm_104","section":"sec_m_reg0","order":"j","body":{"type":"workspace","ref":{"session_id":"reg0","workspace_id":"ws_98"}},"parent":"itm_101"}
{"id":"itm_105","section":"sec_m_reg0","order":"k","body":{"type":"workspace","ref":{"session_id":"reg0","workspace_id":"ws_99"}},"parent":"itm_101","extra":{"archived":true}}
{"id":"itm_106","section":"sec_m_reg0","order":"l4","body":{"type":"workspace","ref":{"session_id":"reg0","workspace_id":"ws_100"}}}
{"id":"itm_107","section":"sec_m_reg0","order":"l4V","body":{"type":"group","name":"G5","collapsed":false}}
{"id":"itm_108","section":"sec_m_reg0","order":"S","body":{"type":"workspace","ref":{"session_id":"reg0","workspace_id":"ws_101"}},"parent":"itm_107"}
{"id":"itm_109","section":"sec_m_reg0","order":"T","body":{"type":"workspace","ref":{"session_id":"reg0","workspace_id":"ws_102"}},"parent":"itm_107"}
{"id":"itm_110","section":"sec_m_reg0","order":"l6","body":{"type":"group","name":"G6","collapsed":false}}
{"id":"itm_111","section":"sec_m_reg0","order":"1l","body":{"type":"workspace","ref":{"session_id":"reg0","workspace_id":"ws_103"}},"parent":"itm_110","extra":{"pinned":true}}
{"id":"itm_112","section":"sec_m_reg0","order":"1l0000000000000000000V","body":{"type":"workspace","ref":{"session_id":"reg0","workspace_id":"ws_104"}},"parent":"itm_110"}
{"id":"itm_113","section":"sec_m_reg0","order":"1l0000000000000000001","body":{"type":"workspace","ref":{"session_id":"reg0","workspace_id":"ws_105"}},"parent":"itm_110"}
{"id":"itm_114","section":"sec_m_reg0","order":"1l0000000000000000004","body":{"type":"workspace","ref":{"session_id":"reg0","workspace_id":"ws_106"}},"parent":"itm_110"}
{"id":"itm_115","section":"sec_m_reg0","order":"1l000000000000000000G","body":{"type":"workspace","ref":{"session_id":"reg0","workspace_id":"ws_107"}},"parent":"itm_110"}
{"id":"itm_116","section":"sec_m_reg0","order":"1l000000000000000000V","body":{"type":"workspace","ref":{"session_id":"reg0","workspace_id":"ws_108"}},"parent":"itm_110"}
{"id":"itm_117","section":"sec_m_reg0","order":"1l000000000000000008","body":{"type":"workspace","ref":{"session_id":"reg0","workspace_id":"ws_109"}},"parent":"itm_110"}
{"id":"itm_118","section":"sec_m_reg0","order":"1l0000000000000000G","body":{"type":"workspace","ref":{"session_id":"reg0","workspace_id":"ws_110"}},"parent":"itm_110"}
{"id":"itm_119","section":"sec_m_reg0","order":"1l0000000000000001","body":{"type":"workspace","ref":{"session_id":"reg0","workspace_id":"ws_111"}},"parent":"itm_110"}
{"id":"itm_120","section":"sec_m_reg0","order":"1l000000000000001","body":{"type":"workspace","ref":{"session_id":"reg0","workspace_id":"ws_112"}},"parent":"itm_110"}
{"id":"itm_121","section":"sec_m_reg0","order":"1l0000002","body":{"type":"workspace","ref":{"session_id":"reg0","workspace_id":"ws_113"}},"parent":"itm_110"}
{"id":"itm_122","section":"sec_m_reg0","order":"1l000000V","body":{"type":"workspace","ref":{"session_id":"reg0","workspace_id":"ws_114"}},"parent":"itm_110"}
{"id":"itm_123","section":"sec_m_reg0","order":"1l004","body":{"type":"workspace","ref":{"session_id":"reg0","workspace_id":"ws_115"}},"parent":"itm_110"}
{"id":"itm_124","section":"sec_m_reg0","order":"1l08","body":{"type":"workspace","ref":{"session_id":"reg0","workspace_id":"ws_116"}},"parent":"itm_110"}
{"id":"itm_125","section":"sec_m_reg0","order":"1l0V","body":{"type":"workspace","ref":{"session_id":"reg0","workspace_id":"ws_117"}},"parent":"itm_110"}
{"id":"itm_126","section":"sec_m_reg0","order":"Oc","body":{"type":"workspace","ref":{"session_id":"reg0","workspace_id":"ws_118"}},"parent":"itm_110"}
{"id":"itm_127","section":"sec_m_reg0","order":"Tt","body":{"type":"workspace","ref":{"session_id":"reg0","workspace_id":"ws_119"}},"parent":"itm_110"}
{"id":"itm_128","section":"sec_m_reg0","order":"Ve","body":{"type":"workspace","ref":{"session_id":"reg0","workspace_id":"ws_120"}},"parent":"itm_110"}
{"id":"itm_129","section":"sec_m_reg0","order":"av","body":{"type":"workspace","ref":{"session_id":"reg0","workspace_id":"ws_121"}},"parent":"itm_110"}
{"id":"itm_130","section":"sec_m_reg0","order":"gC","body":{"type":"workspace","ref":{"session_id":"reg0","workspace_id":"ws_122"}},"parent":"itm_110"}
{"id":"itm_131","section":"sec_m_reg0","order":"gCG","body":{"type":"workspace","ref":{"session_id":"reg0","workspace_id":"ws_123"}},"parent":"itm_110","extra":{"archived":true}}
{"id":"itm_132","section":"sec_m_reg0","order":"gCV","body":{"type":"workspace","ref":{"session_id":"reg0","workspace_id":"ws_124"}},"parent":"itm_110","extra":{"archived":true}}
{"id":"itm_133","section":"sec_m_reg0","order":"h","body":{"type":"workspace","ref":{"session_id":"reg0","workspace_id":"ws_125"}},"parent":"itm_110","extra":{"archived":true}}
{"id":"itm_134","section":"sec_m_reg0","order":"i","body":{"type":"workspace","ref":{"session_id":"reg0","workspace_id":"ws_126"}},"parent":"itm_110","extra":{"archived":true}}
{"id":"itm_135","section":"sec_m_reg0","order":"l8","body":{"type":"workspace","ref":{"session_id":"reg0","workspace_id":"ws_127"}}}
{"id":"itm_136","section":"sec_m_reg0","order":"m","body":{"type":"workspace","ref":{"session_id":"reg0","workspace_id":"ws_128"}}}
{"id":"itm_137","section":"sec_m_reg0","order":"o","body":{"type":"workspace","ref":{"session_id":"reg0","workspace_id":"ws_129"}}}
{"id":"itm_138","section":"sec_m_reg0","order":"p","body":{"type":"workspace","ref":{"session_id":"reg0","workspace_id":"ws_130"}}}
{"id":"itm_139","section":"sec_m_reg0","order":"r","body":{"type":"workspace","ref":{"session_id":"reg0","workspace_id":"ws_131"}}}
{"id":"itm_140","section":"sec_m_reg0","order":"t","body":{"type":"workspace","ref":{"session_id":"reg0","workspace_id":"ws_132"}}}
{"id":"itm_141","section":"sec_m_reg0","order":"u","body":{"type":"workspace","ref":{"session_id":"reg0","workspace_id":"ws_133"}}}
{"id":"itm_142","section":"sec_m_reg0","order":"v","body":{"type":"workspace","ref":{"session_id":"reg0","workspace_id":"ws_134"}}}
{"id":"itm_143","section":"sec_m_reg0","order":"w","body":{"type":"workspace","ref":{"session_id":"reg0","workspace_id":"ws_135"}}}
{"id":"itm_144","section":"sec_m_reg0","order":"x","body":{"type":"workspace","ref":{"session_id":"reg0","workspace_id":"ws_136"}}}
{"id":"itm_145","section":"sec_m_reg0","order":"y","body":{"type":"workspace","ref":{"session_id":"reg0","workspace_id":"ws_137"}}}
{"id":"itm_146","section":"sec_m_reg0","order":"z","body":{"type":"workspace","ref":{"session_id":"reg0","workspace_id":"ws_138"}}}
{"id":"itm_147","section":"sec_m_reg0","order":"zV","body":{"type":"workspace","ref":{"session_id":"reg0","workspace_id":"ws_139"}}}
{"id":"itm_148","section":"sec_m_reg0","order":"zW","body":{"type":"workspace","ref":{"session_id":"reg0","workspace_id":"ws_140"}}}
{"id":"itm_149","section":"sec_m_reg0","order":"zX","body":{"type":"workspace","ref":{"session_id":"reg0","workspace_id":"ws_141"}}}
{"id":"itm_150","section":"sec_m_reg0","order":"zY","body":{"type":"workspace","ref":{"session_id":"reg0","workspace_id":"ws_142"}}}
{"id":"itm_151","section":"sec_m_reg0","order":"za","body":{"type":"workspace","ref":{"session_id":"reg0","workspace_id":"ws_143"}}}
{"id":"itm_152","section":"sec_m_reg0","order":"zb","body":{"type":"workspace","ref":{"session_id":"reg0","workspace_id":"ws_144"}}}
{"id":"itm_153","section":"sec_m_reg0","order":"zc","body":{"type":"workspace","ref":{"session_id":"reg0","workspace_id":"ws_145"}}}
{"id":"itm_154","section":"sec_m_reg0","order":"zd","body":{"type":"workspace","ref":{"session_id":"reg0","workspace_id":"ws_146"}}}
{"id":"itm_155","section":"sec_m_reg0","order":"zdV","body":{"type":"workspace","ref":{"session_id":"reg0","workspace_id":"ws_147"}}}
{"id":"itm_156","section":"sec_m_reg0","order":"ze","body":{"type":"workspace","ref":{"session_id":"reg0","workspace_id":"ws_148"}}}
{"id":"itm_157","section":"sec_m_reg0","order":"zf","body":{"type":"workspace","ref":{"session_id":"reg0","workspace_id":"ws_149"}}}
{"id":"itm_158","section":"sec_m_reg0","order":"zg","body":{"type":"workspace","ref":{"session_id":"reg0","workspace_id":"ws_150"}}}
{"id":"itm_159","section":"sec_m_reg0","order":"zh","body":{"type":"workspace","ref":{"session_id":"reg0","workspace_id":"ws_151"}}}
{"id":"itm_160","section":"sec_m_reg0","order":"zi","body":{"type":"workspace","ref":{"session_id":"reg0","workspace_id":"ws_152"}}}
{"id":"itm_161","section":"sec_m_reg0","order":"zj","body":{"type":"workspace","ref":{"session_id":"reg0","workspace_id":"ws_153"}}}
{"id":"itm_162","section":"sec_m_reg0","order":"zk","body":{"type":"workspace","ref":{"session_id":"reg0","workspace_id":"ws_154"}}}
{"id":"itm_163","section":"sec_m_reg0","order":"zl","body":{"type":"workspace","ref":{"session_id":"reg0","workspace_id":"ws_155"}}}
{"id":"itm_164","section":"sec_m_reg0","order":"zm","body":{"type":"workspace","ref":{"session_id":"reg0","workspace_id":"ws_156"}}}
{"id":"itm_165","section":"sec_m_reg0","order":"zn","body":{"type":"workspace","ref":{"session_id":"reg0","workspace_id":"ws_157"}}}
{"id":"itm_166","section":"sec_m_reg0","order":"zo","body":{"type":"workspace","ref":{"session_id":"reg0","workspace_id":"ws_158"}}}
{"id":"itm_167","section":"sec_m_reg0","order":"zp","body":{"type":"workspace","ref":{"session_id":"reg0","workspace_id":"ws_159"}}}
{"id":"itm_168","section":"sec_m_reg0","order":"zq","body":{"type":"workspace","ref":{"session_id":"reg0","workspace_id":"ws_160"}}}
{"id":"itm_169","section":"sec_m_reg0","order":"zr","body":{"type":"workspace","ref":{"session_id":"reg0","workspace_id":"ws_161"}}}
{"id":"itm_170","section":"sec_m_reg0","order":"zs","body":{"type":"workspace","ref":{"session_id":"reg0","workspace_id":"ws_162"}}}
{"id":"itm_171","section":"sec_m_reg0","order":"zt","body":{"type":"workspace","ref":{"session_id":"reg0","workspace_id":"ws_163"}}}
{"id":"itm_172","section":"sec_m_reg0","order":"zu","body":{"type":"workspace","ref":{"session_id":"reg0","workspace_id":"ws_164"}}}
{"id":"itm_173","section":"sec_m_reg0","order":"zv","body":{"type":"workspace","ref":{"session_id":"reg0","workspace_id":"ws_165"}}}
{"id":"itm_174","section":"sec_m_reg0","order":"zw","body":{"type":"workspace","ref":{"session_id":"reg0","workspace_id":"ws_166"}}}
{"id":"itm_175","section":"sec_m_reg0","order":"zx","body":{"type":"workspace","ref":{"session_id":"reg0","workspace_id":"ws_167"}}}
{"id":"itm_176","section":"sec_m_reg0","order":"zy","body":{"type":"workspace","ref":{"session_id":"reg0","workspace_id":"ws_168"}}}
{"id":"itm_177","section":"sec_m_reg0","order":"zz","body":{"type":"workspace","ref":{"session_id":"reg0","workspace_id":"ws_169"}}}
{"id":"itm_178","section":"sec_m_reg0","order":"zzG","body":{"type":"workspace","ref":{"session_id":"reg0","workspace_id":"ws_170"}}}
{"id":"itm_179","section":"sec_m_reg0","order":"zzV","body":{"type":"workspace","ref":{"session_id":"reg0","workspace_id":"ws_171"}}}
{"id":"itm_180","section":"sec_m_reg0","order":"zzW","body":{"type":"workspace","ref":{"session_id":"reg0","workspace_id":"ws_172"}}}
{"id":"itm_181","section":"sec_m_reg0","order":"zzX","body":{"type":"workspace","ref":{"session_id":"reg0","workspace_id":"ws_173"}}}
{"id":"itm_182","section":"sec_m_reg0","order":"zzY","body":{"type":"workspace","ref":{"session_id":"reg0","workspace_id":"ws_174"}}}
{"id":"itm_183","section":"sec_m_reg0","order":"zzZ","body":{"type":"workspace","ref":{"session_id":"reg0","workspace_id":"ws_175"}}}
{"id":"itm_184","section":"sec_m_reg0","order":"zzb","body":{"type":"workspace","ref":{"session_id":"reg0","workspace_id":"ws_176"}}}
{"id":"itm_185","section":"sec_m_reg0","order":"zzc","body":{"type":"workspace","ref":{"session_id":"reg0","workspace_id":"ws_177"}}}
{"id":"itm_186","section":"sec_m_reg0","order":"zzd","body":{"type":"workspace","ref":{"session_id":"reg0","workspace_id":"ws_178"}}}
{"id":"itm_187","section":"sec_m_reg0","order":"zze","body":{"type":"workspace","ref":{"session_id":"reg0","workspace_id":"ws_179"}}}
{"id":"itm_188","section":"sec_m_reg1","order":"V","body":{"type":"workspace","ref":{"session_id":"reg1","workspace_id":"ws_180"}}}
{"id":"itm_189","section":"sec_m_reg2","order":"W","body":{"type":"workspace","ref":{"session_id":"reg2","workspace_id":"ws_181"}}}
{"id":"itm_190","section":"sec_m_reg2","order":"X","body":{"type":"workspace","ref":{"session_id":"reg2","workspace_id":"ws_182"}}}
{"id":"itm_191","section":"sec_m_reg3","order":"V","body":{"type":"workspace","ref":{"session_id":"reg3","workspace_id":"ws_183"}}}
{"id":"itm_192","section":"sec_m_reg4","order":"V","body":{"type":"workspace","ref":{"session_id":"reg4","workspace_id":"ws_184"}}}
{"id":"itm_193","section":"sec_m_reg5","order":"U","body":{"type":"workspace","ref":{"session_id":"reg5","workspace_id":"ws_185"}}}
{"id":"itm_194","section":"sec_m_reg5","order":"V","body":{"type":"workspace","ref":{"session_id":"reg5","workspace_id":"ws_186"}}}
"""#,
        /// `cmux workspace list` in the daemon's order (`sidebar_position`): resource id, then 1 when
        /// the daemon answers it pinned (`workspace list --pinned true`).
        workspaces: """
ws_2 1
ws_3 1
ws_6 0
ws_8 0
ws_9 0
ws_14 0
ws_22 0
ws_23 0
ws_24 0
ws_52 0
ws_54 0
ws_55 1
ws_56 0
ws_57 0
ws_58 0
ws_59 0
ws_60 0
ws_61 0
ws_62 0
ws_63 0
ws_64 0
ws_65 0
ws_66 0
ws_67 0
ws_68 0
ws_69 0
ws_70 0
ws_71 0
ws_72 0
ws_73 0
ws_74 0
ws_75 0
ws_76 0
ws_77 0
ws_78 0
ws_79 0
ws_80 0
ws_81 0
ws_82 0
ws_83 0
ws_84 0
ws_85 0
ws_86 0
ws_87 0
ws_88 0
ws_89 0
ws_90 0
ws_91 0
ws_92 0
ws_93 0
ws_94 0
ws_95 0
ws_96 0
ws_97 0
ws_98 0
ws_99 0
ws_100 0
ws_101 0
ws_102 0
ws_103 1
ws_104 0
ws_105 0
ws_106 0
ws_107 0
ws_108 0
ws_109 0
ws_110 0
ws_111 0
ws_112 0
ws_113 0
ws_114 0
ws_115 0
ws_116 0
ws_117 0
ws_118 0
ws_119 0
ws_120 0
ws_121 0
ws_122 0
ws_123 0
ws_124 0
ws_125 0
ws_126 0
ws_127 0
ws_128 0
ws_129 0
ws_130 0
ws_131 0
ws_132 0
ws_133 0
ws_134 0
ws_135 0
ws_136 0
ws_137 0
ws_138 0
ws_139 0
ws_140 0
ws_141 0
ws_142 0
ws_143 0
ws_144 0
ws_145 0
ws_146 0
ws_147 0
ws_148 0
ws_149 0
ws_150 0
ws_151 0
ws_152 0
ws_153 0
ws_154 0
ws_155 0
ws_156 0
ws_157 0
ws_158 0
ws_159 0
ws_160 0
ws_161 0
ws_162 0
ws_163 0
ws_164 0
ws_165 0
ws_166 0
ws_167 0
ws_168 0
ws_169 0
ws_170 0
ws_171 0
ws_172 0
ws_173 0
ws_174 0
ws_175 0
ws_176 0
ws_177 0
ws_178 0
ws_179 0
"""
    )
}
