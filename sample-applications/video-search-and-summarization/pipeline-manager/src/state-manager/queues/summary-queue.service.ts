// Copyright (C) 2025 Intel Corporation
// SPDX-License-Identifier: Apache-2.0
import { Injectable } from '@nestjs/common';
import { SummaryQueueItem } from 'src/evam/models/message-broker.model';
import { LlmService } from 'src/language-model/services/llm.service';
import { StateService } from '../services/state.service';
import { EventEmitter2, OnEvent } from '@nestjs/event-emitter';
import {
  PipelineDTOBase,
  PipelineEvents,
  SummaryCompleteRO,
} from 'src/events/Pipeline.events';
import { AppEvents } from 'src/events/app.events';
import { Subject, Subscription, takeUntil } from 'rxjs';
import { ConfigService } from '@nestjs/config';
import { InferenceCountService } from 'src/language-model/services/inference-count.service';

@Injectable()
export class SummaryQueueService {
  waiting: SummaryQueueItem[] = [];
  processing: SummaryQueueItem[] = [];

  private subs = new Subscription();

  private readonly summaryTimeoutMs = 180000;
  private readonly maxSummaryRetries = 6;

  promptingFor = this.$config.get<string>('openai.usecase')! + 'Summary';

  constructor(
    private $config: ConfigService,
    private $state: StateService,
    private $llm: LlmService,
    private $emitter: EventEmitter2,
    private $inferenceCount: InferenceCountService,
  ) {}

  @OnEvent(PipelineEvents.SUMMARY_TRIGGER)
  streamTrigger({ stateId }: PipelineDTOBase) {
    this.waiting.push({ stateId });
  }

  startVideoSummary(data: SummaryQueueItem) {
    this.$inferenceCount.incrementLlmProcessCount();
    const { stateId } = data;

    this.$emitter.emit(PipelineEvents.SUMMARY_PROCESSING, { stateId });

    const state = this.$state.fetch(stateId);

    if (state && Object.values(state.frameSummaries).length > 0) {
      const streamer = new Subject<string>();
      let finalized = false;

      const finalizeSummary = (summary: string) => {
        if (finalized) {
          return;
        }
        finalized = true;
        this.$emitter.emit(PipelineEvents.SUMMARY_COMPLETE, {
          stateId,
          summary,
        });
      };

      const texts = Object.values(state.frameSummaries)
        .sort((a, b) => +a.startFrame - +b.startFrame)
        .map((el) => el.summary);

      const inferenceConfig = this.$llm.getInferenceConfig();

      this.$state.addTextInferenceConfig(stateId, inferenceConfig);

      let mapPrompt = state.systemConfig.summaryMapPrompt;

      if (state.audio && state.audio.transcript.length > 0) {
        const transcripts = state.audio.transcript
          .map((el) =>
            [el.id, `${el.startTime} --> ${el.endTime}`, el.text].join('\n'),
          )
          .join('\n\n');

        if (transcripts) {
          mapPrompt += `Audio transcripts for this video:\n${transcripts}\n\n`;
        }
      }

      const runWithRetry = async () => {
        let attempt = 0;
        while (attempt < this.maxSummaryRetries) {
          attempt += 1;
          try {
            await this.$llm.summarizeMapReduce(
              texts,
              mapPrompt,
              state.systemConfig.summaryReducePrompt,
              state.systemConfig.summarySinglePrompt,
              streamer,
            );
            return;
          } catch (error) {
            console.warn(
              `Summary attempt ${attempt}/${this.maxSummaryRetries} failed for state ${stateId}`,
            );
            if (attempt >= this.maxSummaryRetries) {
              throw error;
            }
            const delayMs = Math.min(1000 * 2 ** (attempt - 1), 10000);
            await new Promise((resolve) => setTimeout(resolve, delayMs));
          }
        }
      };

      runWithRetry().catch((error) => {
        console.error('Error summarizing video:', error);
        finalizeSummary(
          '# Summary of the Video\n\nSummary generation failed due a temporary model connectivity issue. Please retry.',
        );
      });

      setTimeout(() => {
        if (!finalized) {
          console.error(
            `Summary timed out after ${this.summaryTimeoutMs}ms for state ${stateId}`,
          );
          finalizeSummary(
            '# Summary of the Video\n\nSummary generation timed out. Please retry now that the model is healthy.',
          );
          streamer.complete();
        }
      }, this.summaryTimeoutMs);

      let summary = '';

      this.subs.add(
        streamer.subscribe({
          next: (res) => {
            const cleanChunk = (res || '').replace(/[\uFFFD]/g, '');
            summary += cleanChunk;
            this.$emitter.emit(PipelineEvents.SUMMARY_STREAM, {
              stateId,
              streamChunk: cleanChunk,
            });
          },
          complete: () => {
            console.log('SUMMARY COMPLETE', summary);
            finalizeSummary(summary);
          },
          error: () => {
            finalizeSummary(
              '# Summary of the Video\n\nSummary stream failed due a temporary model connectivity issue. Please retry.',
            );
          },
        }),
      );
    }
  }

  @OnEvent(AppEvents.SUMMARY_REMOVED)
  removeSummary(stateId: string) {
    this.waiting = this.waiting.filter((el) => el.stateId !== stateId);
    this.processing = this.processing.filter((el) => el.stateId !== stateId);
  }

  @OnEvent(AppEvents.TICK)
  processQueue() {
    if (this.waiting.length > 0 && this.$inferenceCount.hasLlmSlots()) {
      const queueItem = this.waiting.shift();

      if (queueItem) {
        this.processing.push(queueItem);
        this.startVideoSummary(queueItem);
      }
    }
  }

  @OnEvent(PipelineEvents.SUMMARY_COMPLETE)
  summaryComplete({ stateId }: SummaryCompleteRO) {
    this.$inferenceCount.decrementLlmProcessCount();
    const processingIndex = this.processing.findIndex(
      (el) => el.stateId == stateId,
    );

    if (processingIndex > -1) {
      this.processing.splice(processingIndex, 1);
    }
  }
}
