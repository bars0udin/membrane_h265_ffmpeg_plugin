#include "decoder.h"
#include <string.h>

void handle_destroy_state(UnifexEnv *env, State *state) {
  UNIFEX_UNUSED(env);

  if (state->codec_ctx != NULL) {
    avcodec_free_context(&state->codec_ctx);
  }
}

UNIFEX_TERM create(UnifexEnv *env, char *decoder_name) {
  UNIFEX_TERM res;
  State *state = unifex_alloc_state(env);
  state->codec_ctx = NULL;

#if (LIBAVCODEC_VERSION_MAJOR < 58)
  avcodec_register_all();
#endif
  // A named decoder (a graphics card's, such as h264_cuvid) is tried by
  // name; the caller falls back to the default one when it cannot open.
  int named = decoder_name != NULL && decoder_name[0] != '\0';
  const AVCodec *codec = named ? avcodec_find_decoder_by_name(decoder_name)
                               : avcodec_find_decoder(AV_CODEC_ID_HEVC);
  if (!codec) {
    res = create_result_error(env, "nocodec");
    goto exit_create;
  }

  state->codec_ctx = avcodec_alloc_context3(codec);
  if (!state->codec_ctx) {
    res = create_result_error(env, "codec_alloc");
    goto exit_create;
  }

  if (named) {
    // cuvid holds 4 pictures back unless told otherwise, which a live
    // camera's newest frame would wait behind. Its timestamps go through its
    // own 10 MHz clock and come back in this time base.
    state->codec_ctx->flags |= AV_CODEC_FLAG_LOW_DELAY;
    state->codec_ctx->pkt_timebase = av_make_q(1, 90000);
  }

  // cuvid keeps 25 pictures on the card by default, 310 MB at 4K. Ten
  // cover a 4K stream's reference pictures (6 at most at level 5.x) with
  // room for the one being decoded and the one being handed back.
  AVDictionary *options = NULL;
  if (named && strstr(decoder_name, "_cuvid") != NULL) {
    av_dict_set(&options, "surfaces", "10", 0);
  }
  int opened = avcodec_open2(state->codec_ctx, codec, &options);
  av_dict_free(&options);
  if (opened < 0) {
    res = create_result_error(env, "codec_open");
    goto exit_create;
  }

  res = create_result_ok(env, state);
exit_create:
  unifex_release_state(env, state);
  return res;
}

// What a frame is handed on as. A graphics card's decoder answers NV12,
// which goes on as I420 so the element's output is the same whichever
// decoder ran. Any other format of a card's decoder (10-bit P010) is an
// error, and the element decodes on the processor instead.
static enum AVPixelFormat output_format(int format) {
  switch (format) {
  case AV_PIX_FMT_YUVJ420P:
  case AV_PIX_FMT_YUV420P:
  case AV_PIX_FMT_YUVJ422P:
  case AV_PIX_FMT_YUV422P:
    return (enum AVPixelFormat)format;
  case AV_PIX_FMT_NV12:
    return AV_PIX_FMT_YUV420P;
  default:
    return AV_PIX_FMT_NONE;
  }
}

static void nv12_to_i420(AVFrame *frame, uint8_t *out) {
  int width = frame->width, height = frame->height;
  int chroma_width = (width + 1) / 2, chroma_height = (height + 1) / 2;
  uint8_t *u = out + width * height;
  uint8_t *v = u + chroma_width * chroma_height;

  for (int y = 0; y < height; y++) {
    memcpy(out + y * width, frame->data[0] + y * frame->linesize[0], width);
  }

  for (int y = 0; y < chroma_height; y++) {
    const uint8_t *row = frame->data[1] + y * frame->linesize[1];
    for (int x = 0; x < chroma_width; x++) {
      u[y * chroma_width + x] = row[2 * x];
      v[y * chroma_width + x] = row[2 * x + 1];
    }
  }
}

static int get_frames(UnifexEnv *env, AVPacket *pkt,
                      UnifexPayload ***ret_frames,
                      int64_t **best_effort_timestamps, int *max_frames,
                      int *frame_cnt, int use_shm, State *state) {
  AVFrame *frame = av_frame_alloc();
  UnifexPayload **frames = unifex_alloc((*max_frames) * sizeof(*frames));
  int64_t *timestamps = unifex_alloc((*max_frames) * sizeof(*timestamps));

  int ret = avcodec_send_packet(state->codec_ctx, pkt);
  if (ret < 0) {
    ret = DECODER_SEND_PKT_ERROR;
    goto exit_get_frames;
  }

  ret = avcodec_receive_frame(state->codec_ctx, frame);
  while (ret != AVERROR(EAGAIN) && ret != AVERROR_EOF) {
    if (ret < 0) {
      ret = DECODER_DECODE_ERROR;
      goto exit_get_frames;
    }

    if (*frame_cnt >= (*max_frames)) {
      *max_frames *= 2;
      frames = unifex_realloc(frames, (*max_frames) * sizeof(*frames));
      timestamps =
          unifex_realloc(timestamps, (*max_frames) * sizeof(*timestamps));
    }

    enum AVPixelFormat out_fmt = output_format(frame->format);
    if (out_fmt == AV_PIX_FMT_NONE) {
      ret = DECODER_DECODE_ERROR;
      goto exit_get_frames;
    }

    size_t payload_size =
        av_image_get_buffer_size(out_fmt, frame->width, frame->height, 1);

    frames[*frame_cnt] = unifex_alloc(sizeof(UnifexPayload));

    UnifexPayloadType payload_type;
    if (use_shm) {
      payload_type = UNIFEX_PAYLOAD_SHM;
    } else {
      payload_type = UNIFEX_PAYLOAD_BINARY;
    }
    unifex_payload_alloc(env, payload_type, payload_size, frames[*frame_cnt]);
    timestamps[*frame_cnt] = frame->best_effort_timestamp;

    if (frame->format == AV_PIX_FMT_NV12) {
      nv12_to_i420(frame, frames[*frame_cnt]->data);
    } else {
      av_image_copy_to_buffer(
          frames[*frame_cnt]->data, payload_size,
          (const uint8_t *const *)frame->data, (const int *)frame->linesize,
          (enum AVPixelFormat)frame->format, frame->width, frame->height, 1);
    }

    (*frame_cnt)++;

    ret = avcodec_receive_frame(state->codec_ctx, frame);
  }
  ret = 0;
exit_get_frames:
  *ret_frames = frames;
  *best_effort_timestamps = timestamps;
  av_frame_free(&frame);
  return ret;
}

// Frees the decoder now rather than when the BEAM collects its state: a
// card holds memory for each decoder, and the next one may not fit beside it.
UNIFEX_TERM destroy(UnifexEnv *env, State *state) {
  if (state->codec_ctx != NULL) {
    avcodec_free_context(&state->codec_ctx);
  }
  return destroy_result_ok(env);
}

UNIFEX_TERM decode(UnifexEnv *env, UnifexPayload *payload, int64_t pts,
                   int64_t dts, int use_shm, State *state) {
  UNIFEX_TERM res_term;
  if (state->codec_ctx == NULL) {
    return decode_result_error(env, "closed");
  }
  AVPacket *pkt = NULL;
  int max_frames = 16, frame_cnt = 0;
  UnifexPayload **out_frames = NULL;
  int64_t *pts_list = NULL;
  pkt = av_packet_alloc();
  pkt->data = payload->data;
  pkt->size = payload->size;
  pkt->dts = dts;
  pkt->pts = pts;

  int ret = 0;
  if (pkt->size > 0) {
    ret = get_frames(env, pkt, &out_frames, &pts_list, &max_frames, &frame_cnt,
                     use_shm, state);
  }

  switch (ret) {
  case DECODER_SEND_PKT_ERROR:
    res_term = decode_result_error(env, "send_pkt");
    break;
  case DECODER_DECODE_ERROR:
    res_term = decode_result_error(env, "decode");
    break;
  default:
    res_term =
        decode_result_ok(env, pts_list, frame_cnt, out_frames, frame_cnt);
  }

  if (out_frames != NULL) {
    for (int i = 0; i < frame_cnt; i++) {
      if (out_frames[i] != NULL) {
        unifex_payload_release(out_frames[i]);
        unifex_free(out_frames[i]);
      }
    }
    unifex_free(out_frames);
  }
  if (pts_list != NULL) {
    unifex_free(pts_list);
  }

  av_packet_free(&pkt);
  return res_term;
}

UNIFEX_TERM flush(UnifexEnv *env, int use_shm, State *state) {
  UNIFEX_TERM res_term;
  if (state->codec_ctx == NULL) {
    return flush_result_error(env, "closed");
  }
  int max_frames = 8, frame_cnt = 0;
  UnifexPayload **out_frames = NULL;
  int64_t *pts_list = NULL;

  int ret = get_frames(env, NULL, &out_frames, &pts_list, &max_frames,
                       &frame_cnt, use_shm, state);

  switch (ret) {
  case DECODER_SEND_PKT_ERROR:
    res_term = flush_result_error(env, "send_pkt");
    break;
  case DECODER_DECODE_ERROR:
    res_term = flush_result_error(env, "decode");
    break;
  default:
    res_term = flush_result_ok(env, pts_list, frame_cnt, out_frames, frame_cnt);
  }

  if (out_frames != NULL) {
    for (int i = 0; i < frame_cnt; i++) {
      if (out_frames[i] != NULL) {
        unifex_payload_release(out_frames[i]);
        unifex_free(out_frames[i]);
      }
    }
    unifex_free(out_frames);
  }
  if (pts_list != NULL) {
    unifex_free(pts_list);
  }

  return res_term;
}

UNIFEX_TERM get_metadata(UnifexEnv *env, State *state) {
  char *pix_format;
  if (state->codec_ctx == NULL) {
    return get_metadata_result_error_pix_fmt(env);
  }
  switch (state->codec_ctx->pix_fmt) {
  case AV_PIX_FMT_YUVJ420P:
  case AV_PIX_FMT_YUV420P:
  case AV_PIX_FMT_NV12:
    pix_format = "I420";
    break;
  case AV_PIX_FMT_YUVJ422P:
  case AV_PIX_FMT_YUV422P:
    pix_format = "I422";
    break;
  default:
    return get_metadata_result_error_pix_fmt(env);
  }
  return get_metadata_result_ok(env, state->codec_ctx->width,
                                state->codec_ctx->height, pix_format);
}
