"""Reference replay for the Swift dumbbell curl counter."""

import math
from collections import deque

from inspect_recording import VECTOR_FIELDS

WINDOW_SECONDS = 0.20
MAXIMUM_GAP = 0.20
MINIMUM_INTERVAL = 0.90
QUIET_RATE = 0.20
MINIMUM_PEAK_RATE = 1.50
MINIMUM_LIFT = 0.45
RETURN_FRACTION = 0.85
ASSISTED_RETURN_FRACTION = 0.70
MINIMUM_GRAVITY_COSINE = 0.90
MINIMUM_TURN_RETURN = 0.50


def _gravity_at_start(gravity, start):
    length_product = math.sqrt(sum(v * v for v in gravity)) * math.sqrt(
        sum(v * v for v in start)
    )
    if length_product <= 0 or not math.isfinite(length_product):
        return False
    dot = sum(v * initial for v, initial in zip(gravity, start))
    return dot / length_product >= MINIMUM_GRAVITY_COSINE


def replay_curl(samples):
    """Yield (count, gap count) after each sample from a single set."""
    count = gaps = 0
    phase = "waiting_for_quiet"
    window = deque()
    rate_sum = 0.0
    previous = last_count_time = None
    start_gravity = None
    angle = highest_angle = 0.0
    reached_peak = False
    bottom = None
    bottom_angle = 0.0
    next_reached_peak = False

    for sample in samples:
        timestamp = sample["t_s"]
        if (
            not math.isfinite(timestamp)
            or timestamp < 0
            or (previous is not None and timestamp <= previous["t_s"])
            or not all(
                math.isfinite(v) for field in VECTOR_FIELDS for v in sample[field]
            )
        ):
            yield count, gaps
            continue

        interval = timestamp - previous["t_s"] if previous is not None else 0.0
        # Match the Swift counter's rounding allowance for two uptime timestamps.
        tolerance = min(1e-6, 2 * math.ulp(max(1.0, timestamp)))
        if interval > MAXIMUM_GAP + tolerance:
            gaps += 1
            phase = "waiting_for_quiet"
            window.clear()
            rate_sum = 0.0

        rate = -sample["rotation_rate_rad_s"][1]
        window.append((timestamp, rate))
        rate_sum += rate
        while window[0][0] < timestamp - WINDOW_SECONDS:
            rate_sum -= window.popleft()[1]
        smooth_rate = rate_sum / len(window)
        prior = previous
        previous = sample

        if phase == "waiting_for_quiet":
            if abs(smooth_rate) <= QUIET_RATE:
                phase = "ready"
            yield count, gaps
            continue
        if phase == "ready":
            if smooth_rate <= QUIET_RATE:
                yield count, gaps
                continue
            start_gravity = prior["gravity_g"]
            angle = highest_angle = 0.0
            reached_peak = False
            bottom = None
            phase = "moving"

        angle += smooth_rate * interval
        ended_at = None
        if bottom is not None:
            next_reached_peak |= smooth_rate >= MINIMUM_PEAK_RATE
            if next_reached_peak and angle - bottom_angle >= MINIMUM_LIFT:
                # Confirm at the turn, preserving the rise already seen in the next rep.
                ended_at = bottom["t_s"]
                start_gravity = bottom["gravity_g"]
                angle -= bottom_angle
                highest_angle = 0.0
                reached_peak = True
                bottom = None
        if angle > highest_angle:
            highest_angle = angle
            bottom = None
        reached_peak = reached_peak or smooth_rate >= MINIMUM_PEAK_RATE
        if not reached_peak or highest_angle < MINIMUM_LIFT:
            if angle <= 0:
                phase = "ready"
        elif smooth_rate < 0:
            returned = highest_angle - angle
            gravity_confirms_return = (
                returned >= ASSISTED_RETURN_FRACTION * highest_angle
                and _gravity_at_start(sample["gravity_g"], start_gravity)
            )
            if returned >= RETURN_FRACTION * highest_angle or gravity_confirms_return:
                phase = "ready"
                ended_at = timestamp
            elif (
                returned >= MINIMUM_LIFT
                and returned >= MINIMUM_TURN_RETURN * highest_angle
                and (bottom is None or angle < bottom_angle)
            ):
                bottom = sample
                bottom_angle = angle
                next_reached_peak = False
        if ended_at is not None and (
            last_count_time is None or ended_at - last_count_time >= MINIMUM_INTERVAL
        ):
            count += 1
            last_count_time = ended_at
        yield count, gaps
