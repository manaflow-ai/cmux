// IconName lives in CmuxNextCompat so domain targets (CmuxNextBridge) can name icons without
// depending on CmuxNextIcons; every module that imports CmuxNextIcons keeps seeing IconName.
@_exported public import CmuxNextCompat
