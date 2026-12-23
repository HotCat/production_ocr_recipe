#ifndef PRODUCTION_OCR_MINDVISION_FRAME_SPEED_HPP
#define PRODUCTION_OCR_MINDVISION_FRAME_SPEED_HPP

#include "CameraApi.h"
#include <ostream>

namespace mindvision {

// Mode indices are device-specific: some USB models expose only 0 and 1.
// The SDK defines the valid range as 0 .. iFrameSpeedDesc - 1.
inline bool setHighestFrameSpeed(CameraHandle camera,
                                 const tSdkCameraCapbility& capability,
                                 std::ostream& log) {
    if (capability.iFrameSpeedDesc <= 0) {
        log << "[MindVision] WARNING: no frame-speed modes reported; keeping current speed" << std::endl;
        return false;
    }
    const int highest = capability.iFrameSpeedDesc - 1;
    const int status = CameraSetFrameSpeed(camera, highest);
    if (status != CAMERA_STATUS_SUCCESS) {
        log << "[MindVision] WARNING: cannot set highest frame-speed mode=" << highest
            << " status=" << status << std::endl;
        return false;
    }
    int actual = -1;
    const int readStatus = CameraGetFrameSpeed(camera, &actual);
    if (readStatus != CAMERA_STATUS_SUCCESS || actual != highest) {
        log << "[MindVision] WARNING: frame-speed verification failed; requested=" << highest
            << " actual=" << actual << " status=" << readStatus << std::endl;
        return false;
    }
    log << "[MindVision] Highest frame-speed mode=" << actual
        << " (supported modes=" << capability.iFrameSpeedDesc << ")" << std::endl;
    return true;
}

} // namespace mindvision
#endif
