use super::*;

#[test]
fn shape_names_image_and_size() {
    assert_eq!(shape("autocloud", 2, 2048), "autocloud@2x2048");
}
