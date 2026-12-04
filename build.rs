use std::path::PathBuf;

fn main() -> Result<(), Box<dyn std::error::Error>> {
    let proto_root = PathBuf::from("proto");
    let protos = [
        "proto/service_detector/broadcast_message.proto",
        "proto/ps_rpc/common.proto",
        "proto/ps_rpc/request_base.proto",
        "proto/ps_rpc/event/event.proto",
        "proto/ps_rpc/client.proto",
        "proto/ps_rpc/session.proto",
        "proto/ps_rpc/service.proto",
        "proto/ps_rpc/streaming/common.proto",
        "proto/ps_rpc/streaming/body_tracking.proto",
        "proto/ps_rpc/streaming/eye_tracking.proto",
        "proto/ps_rpc/streaming/face_tracking.proto",
        "proto/ps_rpc/streaming/hand_tracking.proto",
        "proto/ps_rpc/streaming/motion_tracking.proto",
        "proto/ps_rpc/streaming/streaming.proto",
        "proto/ps_rpc/streaming/mr/mr.proto",
        "proto/ps_rpc/streaming/mr/pico_scene_capture.proto",
        "proto/ps_rpc/streaming/mr/pico_spatial_anchor.proto",
        "proto/ps_rpc/streaming/mr/pico_spatial_mesh.proto",
        "proto/ps_rpc/streaming/mr/pico_spatial_sensing.proto",
        "proto/ps_rpc/streaming/passthrough/fb_passthrough.proto",
        "proto/ps_rpc/pico_connect/desktop.proto",
        "proto/ps_rpc/pico_connect/steamvr.proto",
        "proto/ps_rpc/pico_connect/pico_connect.proto",
        "proto/ps_rpc/openxr_runtime/openxr_runtime.proto",
        "proto/ps_rpc/pdc/hub_service.proto",
        "proto/ps_rpc/pdc/pdc.proto",
    ];

    for p in &protos {
        println!("cargo:rerun-if-changed={p}");
    }

    let mut config = prost_build::Config::new();
    config.compile_protos(&protos, &[&proto_root])?;
    Ok(())
}
