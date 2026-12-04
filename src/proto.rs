//! Generated protobuf definitions extracted from PICO Connect v20.6.7.8.

pub mod ps_service {
    include!(concat!(env!("OUT_DIR"), "/ps_service.rs"));
}

pub mod ps_rpc {
    include!(concat!(env!("OUT_DIR"), "/ps_rpc.rs"));

    pub mod pico_connect {
        include!(concat!(env!("OUT_DIR"), "/ps_rpc.pico_connect.rs"));
    }

    pub mod openxr_runtime {
        include!(concat!(env!("OUT_DIR"), "/ps_rpc.openxr_runtime.rs"));
    }

    pub mod pdc {
        include!(concat!(env!("OUT_DIR"), "/ps_rpc.pdc.rs"));
    }
}

/// Exact protobuf full_name strings used in `ps_rpc.EventMessage.event_type` on the wire.
pub mod event_types {
    // Channel 0 service events (verified exact short wire names on live PICO Space Pro / swan)
    pub const ALLOCATE_SWITCH_CHANNEL: &str = "AllocateSwitchChannelEvent";
    pub const RELEASE_SWITCH_CHANNEL: &str = "ReleaseSwitchChannelEvent";

    // Switch type string for PICO Connect (`SwitchPicoConnectExternal::GetSwitchType()`)
    pub const SWITCH_TYPE_PICO_CONNECT: &str = "PICOConnect";

    // PICO Connect handshake & session control
    pub const INITIALIZE_PICO_CONNECT_INFO: &str =
        "ps_rpc.pico_connect.InitializePICOConnectInfoEvent";
    pub const APPLY_CONNECT_PERMISSION_REQ: &str =
        "ps_rpc.pico_connect.ApplyConnectPermissionRequest";
    pub const APPLY_CONNECT_PERMISSION_RESP: &str =
        "ps_rpc.pico_connect.ApplyConnectPermissionResponse";
    pub const RESET_CONNECT_PERMISSION: &str = "ps_rpc.pico_connect.ResetConnectPermissionEvent";
    pub const UPDATE_DEVICE_STATE: &str = "ps_rpc.pico_connect.UpdateDeviceStateEvent";
    pub const UPDATE_EXTERNAL_DEVICE_LIST: &str =
        "ps_rpc.pico_connect.UpdateExternalDeviceListEvent";
    pub const CONNECT_TO_EXTERNAL_DEVICE_REQ: &str =
        "ps_rpc.pico_connect.ConnectToExternalDeviceRequest";
    pub const CONNECT_TO_EXTERNAL_DEVICE_RESP: &str =
        "ps_rpc.pico_connect.ConnectToExternalDeviceResponse";
    pub const CANCEL_WIFI_CONNECT_CONFIRM_REQ: &str =
        "ps_rpc.pico_connect.CancelWifiConnectConfirmRequest";
    pub const DISCONNECT_FROM_PEER_DEVICE_REQ: &str =
        "ps_rpc.pico_connect.DisconnectFromPeerDeviceRequest";
    pub const DISCONNECT_FROM_PEER_DEVICE_RESP: &str =
        "ps_rpc.pico_connect.DisconnectFromPeerDeviceResponse";
    pub const SET_STREAMING_SESSION_PARAM_REQ: &str =
        "ps_rpc.pico_connect.SetStreamingSessionParamRequest";
    pub const SET_STREAMING_SESSION_PARAM_RESP: &str =
        "ps_rpc.pico_connect.SetStreamingSessionParamResponse";
    pub const CHANGE_AUDIO_STREAM_PARAM: &str = "ps_rpc.pico_connect.ChangeAudioStreamParamEvent";
    pub const CHANGE_CONFIG: &str = "ps_rpc.pico_connect.ChangeConfigEvent";
    pub const DYNAMIC_COMMAND: &str = "ps_rpc.pico_connect.DynamicCommandEvent";
    pub const DESKTOP_STREAMING_HMD: &str = "ps_rpc.pico_connect.DesktopStreamingHmdEvent";
    pub const UPDATE_STREAMING_STATISTICS: &str =
        "ps_rpc.pico_connect.UpdateStreamingStatisticsEvent";
    pub const UPDATE_DESKTOP_STREAMING_STATISTICS: &str =
        "ps_rpc.pico_connect.UpdateDesktopStreamingStatisticsEvent";
    pub const CLIPBOARD_UPDATE: &str = "ps_rpc.pico_connect.ClipboardUpdateEvent";
    pub const UPDATE_ACCOUNT_LOGIN_INFO: &str = "ps_rpc.pico_connect.UpdateAccountLoginInfoEvent";
    pub const UPDATE_PICO_CONNECT_APP_INFO: &str =
        "ps_rpc.pico_connect.UpdatePICOConnectAppInfoEvent";

    // Desktop streaming events
    pub const START_DISPLAY_DETECT_REQ: &str = "ps_rpc.pico_connect.StartDisplayDetectRequest";
    pub const START_DISPLAY_DETECT_RESP: &str = "ps_rpc.pico_connect.StartDisplayDetectResponse";
    pub const STOP_DISPLAY_DETECT_REQ: &str = "ps_rpc.pico_connect.StopDisplayDetectRequest";
    pub const STOP_DISPLAY_DETECT_RESP: &str = "ps_rpc.pico_connect.StopDisplayDetectResponse";
    pub const UPDATE_DISPLAY: &str = "ps_rpc.pico_connect.UpdateDisplayEvent";
    pub const LAUNCH_DISPLAY_REQ: &str = "ps_rpc.pico_connect.LaunchDisplayRequest";
    pub const LAUNCH_DISPLAY_RESP: &str = "ps_rpc.pico_connect.LaunchDisplayResponse";
    pub const ADD_VIRTUAL_DISPLAY_REQ: &str = "ps_rpc.pico_connect.AddVirtualDisplayRequest";
    pub const ADD_VIRTUAL_DISPLAY_RESP: &str = "ps_rpc.pico_connect.AddVirtualDisplayResponse";
    pub const CLOSE_DISPLAY_REQ: &str = "ps_rpc.pico_connect.CloseDisplayRequest";
    pub const CLOSE_DISPLAY_RESP: &str = "ps_rpc.pico_connect.CloseDisplayResponse";
    pub const START_DISPLAY_STREAMING_REQ: &str =
        "ps_rpc.pico_connect.StartDisplayStreamingRequest";
    pub const START_DISPLAY_STREAMING_RESP: &str =
        "ps_rpc.pico_connect.StartDisplayStreamingResponse";
    pub const CHANGE_DISPLAY_STREAMING_PARAM_REQ: &str =
        "ps_rpc.pico_connect.ChangeDisplayStreamingParamRequest";
    pub const CHANGE_DISPLAY_STREAMING_PARAM_RESP: &str =
        "ps_rpc.pico_connect.ChangeDisplayStreamingParamResponse";
    pub const STOP_DISPLAY_STREAMING_REQ: &str = "ps_rpc.pico_connect.StopDisplayStreamingRequest";
    pub const STOP_DISPLAY_STREAMING_RESP: &str =
        "ps_rpc.pico_connect.StopDisplayStreamingResponse";
    pub const SET_DISPLAY_RESOLUTION_REQ: &str = "ps_rpc.pico_connect.SetDisplayResolutionRequest";
    pub const SET_DISPLAY_RESOLUTION_RESP: &str =
        "ps_rpc.pico_connect.SetDisplayResolutionResponse";
    pub const CHANGE_DISPLAY_WINDOW_LAYOUT: &str =
        "ps_rpc.pico_connect.ChangeDisplayWindowLayoutEvent";
    pub const UPDATE_DISPLAY_LAYOUT: &str = "ps_rpc.pico_connect.UpdateDisplayLayoutEvent";
    pub const CHANGE_AUDIO_PAUSE_STATE: &str = "ps_rpc.pico_connect.ChangeAudioPauseStateEvent";
    pub const MOTION_EVENT: &str = "ps_rpc.pico_connect.MotionEvent";
    pub const MULTI_MOTION_EVENT: &str = "ps_rpc.pico_connect.MultiMotionEvent";
    pub const MULTIPLE_TOUCH_EVENT: &str = "ps_rpc.pico_connect.MultipleTouchEvent";
    pub const INPUT_DEVICE_EVENT: &str = "ps_rpc.pico_connect.InputDeviceEvent";
    pub const XR_SHELL_INPUT_BUTTON: &str = "ps_rpc.pico_connect.XRShellInputButtonEvent";
    pub const TOGGLE_VIRTUAL_KEYBOARD: &str = "ps_rpc.pico_connect.ToggleVirtualKeyboardEvent";
    pub const MOUSE_CURSOR_STYLE: &str = "ps_rpc.pico_connect.MouseCursorStyleEvent";
    pub const SET_PRIVACY_MODE_REQ: &str = "ps_rpc.pico_connect.SetPrivacyModeRequest";
    pub const SET_PRIVACY_MODE_RESP: &str = "ps_rpc.pico_connect.SetPrivacyModeResponse";

    // PC-to-HMD reverse keyboard/mouse sharing (PCH / 鼠标跨屏联动)
    pub const PCH_ENABLE: &str = "ps_rpc.pico_connect.PCHEnableEvent";
    pub const PCH_ACTIVE: &str = "ps_rpc.pico_connect.PCHActiveEvent";
    pub const PCH_REQUEST: &str = "ps_rpc.pico_connect.PCHRequestEvent";
    pub const PCH_WINDOW_MAP: &str = "ps_rpc.pico_connect.PCHWindowMapEvent";

    // SteamVR / OpenXR VR streaming events
    pub const GET_STEAMVR_STATE_REQ: &str = "ps_rpc.pico_connect.GetSteamVRStateRequest";
    pub const GET_STEAMVR_STATE_RESP: &str = "ps_rpc.pico_connect.GetSteamVRStateResponse";
    pub const UPDATE_STEAMVR_STATE: &str = "ps_rpc.pico_connect.UpdateSteamVRStateEvent";
    pub const LAUNCH_STEAMVR_REQ: &str = "ps_rpc.pico_connect.LaunchSteamVRRequest";
    pub const LAUNCH_STEAMVR_RESP: &str = "ps_rpc.pico_connect.LaunchSteamVRResponse";
    pub const INITIALIZE_STEAMVR_DRIVER_REQ: &str =
        "ps_rpc.pico_connect.InitializeSteamVRDriverRequest";
    pub const INITIALIZE_STEAMVR_DRIVER_RESP: &str =
        "ps_rpc.pico_connect.InitializeSteamVRDriverResponse";
    pub const START_STEAMVR_DRIVER_REQ: &str = "ps_rpc.pico_connect.StartSteamVRDriverRequest";
    pub const START_STEAMVR_DRIVER_RESP: &str = "ps_rpc.pico_connect.StartSteamVRDriverResponse";
    pub const STOP_STEAMVR_DRIVER_REQ: &str = "ps_rpc.pico_connect.StopSteamVRDriverRequest";
    pub const STOP_STEAMVR_DRIVER_RESP: &str = "ps_rpc.pico_connect.StopSteamVRDriverResponse";
    pub const START_STEAMVR_STREAMING_REQ: &str =
        "ps_rpc.pico_connect.StartSteamVRStreamingRequest";
    pub const START_STEAMVR_STREAMING_RESP: &str =
        "ps_rpc.pico_connect.StartSteamVRStreamingResponse";
    pub const STOP_STEAMVR_STREAMING_REQ: &str = "ps_rpc.pico_connect.StopSteamVRStreamingRequest";
    pub const STOP_STEAMVR_STREAMING_RESP: &str =
        "ps_rpc.pico_connect.StopSteamVRStreamingResponse";
    pub const CHANGE_FRAME_RATE: &str = "ps_rpc.pico_connect.ChangeFrameRateEvent";
    pub const CHANGE_HALF_FRAME_RATE_FLAG: &str =
        "ps_rpc.pico_connect.ChangeHalfFrameRateFlagEvent";
    pub const CHANGE_HAND_INTERACTIVE_FLAG: &str =
        "ps_rpc.pico_connect.ChangeHandInteractiveFlagEvent";
    pub const DEVICE_POSE_ADJUSTMENT: &str = "ps_rpc.pico_connect.DevicePoseAdjustmentEvent";
    pub const START_OPENXR_STREAMING: &str = "ps_rpc.openxr_runtime.StartOpenXRStreaming";
    pub const STOP_OPENXR_STREAMING: &str = "ps_rpc.openxr_runtime.StopOpenXRStreaming";

    // High-frequency VR tracking & haptics events (sent over EventStream channel)
    pub const DEVICE_POSE: &str = "ps_rpc.DevicePoseEvent";
    pub const VIEW_LOCATIONS: &str = "ps_rpc.ViewLocationsEvent";
    pub const CONTROLLER_BUTTON: &str = "ps_rpc.ControllerButtonEvent";
    pub const CONTROLLER_STATE: &str = "ps_rpc.ControllerStateEvent";
    pub const CONTROLLER_VIBRATION: &str = "ps_rpc.ControllerVibrationEvent";
    pub const FOV_CHANGED: &str = "ps_rpc.FovChangedEvent";
    pub const IPD_CHANGED: &str = "ps_rpc.IpdChangedEvent";
    pub const UPDATE_LOCAL_SPACE_HEIGHT: &str = "ps_rpc.UpdateLocalSpaceHeightEvent";
    pub const DEVICE_TRACKING_ORIGIN: &str = "ps_rpc.DeviceTrackingOriginEvent";
    pub const DEVICE_BATTERY_VOLUMES: &str = "ps_rpc.DeviceBatteryVolumesEvent";
    pub const HAND_TRACKING_DATA: &str = "ps_rpc.HandJointLocationsEvent";
    pub const CHANGE_HAND_TRACKING_STATE: &str = "ps_rpc.ChangeHandTrackingStateEvent";
    pub const EYE_TRACKING_DATA: &str = "ps_rpc.EyeTrackingDataEvent";
    pub const CHANGE_EYE_TRACKING_STATE: &str = "ps_rpc.ChangeEyeTrackingStateEvent";
    pub const FACIAL_SIMULATION_DATA: &str = "ps_rpc.FacialSimulationDataEvent";
    pub const CHANGE_FACE_TRACKING_STATE: &str = "ps_rpc.ChangeFaceTrackingStateEvent";
    pub const BODY_JOINT_LOCATIONS: &str = "ps_rpc.BodyJointLocationsEvent";
    pub const CHANGE_BODY_TRACKING_STATE: &str = "ps_rpc.ChangeBodyTrackingStateEvent";
    pub const SYNC_MANAGER_STATS: &str = "ps_rpc.SyncManagerStatsEvent";
}

/// Controller button bitmask (`ps_common::ControllerButton::KeyStateBitmask`).
pub mod controller_buttons {
    pub const AX_CLICK: u32 = 1 << 0;
    pub const AX_TOUCH: u32 = 1 << 1;
    pub const BY_CLICK: u32 = 1 << 2;
    pub const BY_TOUCH: u32 = 1 << 3;
    pub const ROCKER_TOUCH: u32 = 1 << 4;
    pub const ROCKER_CLICK: u32 = 1 << 5;
    pub const TRIGGER_CLICK: u32 = 1 << 6;
    pub const TRIGGER_TOUCH: u32 = 1 << 7;
    pub const HOME_CLICK: u32 = 1 << 8;
    pub const GRIP_CLICK: u32 = 1 << 9;
    pub const RESERVED_1: u32 = 1 << 10;
    pub const RESERVED_2: u32 = 1 << 11;
    pub const MENU_CLICK: u32 = 1 << 12;
    pub const THUMBREST_TOUCH: u32 = 1 << 13;
}

/// Helper to construct an `EventMessage` from any prost `Message`.
pub fn make_event_message<M: prost::Message>(event_type: &str, msg: &M) -> ps_rpc::EventMessage {
    ps_rpc::EventMessage {
        event_id: 0,
        event_type: event_type.as_bytes().to_vec(),
        contents: msg.encode_to_vec(),
    }
}

/// Helper for an OK `ps_rpc::Result`.
pub fn ok_result() -> Option<ps_rpc::Result> {
    Some(ps_rpc::Result {
        result_code: 0,
        description: "success".to_string(),
    })
}

/// Helper for an error `ps_rpc::Result`.
pub fn err_result(code: i32, desc: impl Into<String>) -> Option<ps_rpc::Result> {
    Some(ps_rpc::Result {
        result_code: code,
        description: desc.into(),
    })
}
