use serde::Deserialize;
use serde_json::Value;

#[derive(Deserialize)]
pub(crate) struct PageStill {
    width: u32,
    height: u32,
    #[serde(default)]
    answer: Value,
}

pub(crate) fn rects(PageStill { width, height, answer }: PageStill) -> Vec<[[u32; 2]; 2]> {
    let Ok(values) = serde_json::from_value::<Vec<f64>>(answer) else { return vec![] };
    let (boxes, remainder) = values.as_chunks::<4>();
    if !remainder.is_empty() || width == 0 || height == 0 {
        return vec![];
    }
    let (pixels_x, pixels_y) = (f64::from(width), f64::from(height));
    boxes
        .iter()
        .filter_map(|&[left, top, box_width, box_height]| {
            let right = (left + box_width).min(1.0);
            let bottom = (top + box_height).min(1.0);
            let left = left.max(0.0);
            let top = top.max(0.0);
            if left >= right || top >= bottom {
                return None;
            }
            let left = (left * pixels_x).floor() as u32;
            let right = (right * pixels_x).ceil() as u32;
            let top = (top * pixels_y).floor() as u32;
            let bottom = (bottom * pixels_y).ceil() as u32;
            Some([[left, height - bottom], [right - left, bottom - top]])
        })
        .collect()
}
