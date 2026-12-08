# Third-party notices

## Speaker diarization models

Alembic's optional voice diarization ships two Core ML models in
`Alembic.app/Contents/Resources/`:

- `FBank.mlmodelc`
- `Embedding.mlmodelc`

They are from [`FluidInference/speaker-diarization-coreml`](https://huggingface.co/FluidInference/speaker-diarization-coreml)
at revision `7eab74f3463c736418d0eb10296261ae581146c9`, part of its
Community-1 artifact set, and are licensed under the
[Creative Commons Attribution 4.0 International license (CC-BY-4.0)](https://creativecommons.org/licenses/by/4.0/).
Alembic uses them unchanged; `fetch-models.sh` downloads them at build time and
checks each file against `models.sha256`.

**Attribution.** These files are **modified Core ML conversions**:

- The underlying Community-1 pipeline is published by **pyannote** under
  CC-BY-4.0: <https://huggingface.co/pyannote/speaker-diarization-community-1>.
  `Embedding.mlmodelc` is converted from its `embedding/pytorch_model.bin`
  (**WeSpeaker** ResNet34); `FBank.mlmodelc` is the feature-extraction graph
  configured from that embedding checkpoint.
- The Community-1 artifact set also includes PLDA parameters from **Brno
  University of Technology / BUT Speech@FIT** (CC-BY-4.0); Alembic does not
  ship those files.
- **Fluid Inference** converted the PyTorch components to Core ML, introduced
  fixed and enumerated input shapes, applied mixed-precision storage where
  recorded in the model metadata, separated the FBank frontend from the
  embedding backend, and compiled packages for Apple platforms.

The model repository's `NOTICE.md`, `PROVENANCE.md` and `provenance.json`
give the full license scope and provenance. Fluid Inference can grant rights
only to the extent it is authorized to do so; this notice does not restrict or
replace rights granted directly by upstream licensors.

### Citations

Speaker segmentation:

```bibtex
@inproceedings{Plaquet23,
  author={Alexis Plaquet and Hervé Bredin},
  title={{Powerset multi-class cross entropy loss for neural speaker diarization}},
  year=2023,
  booktitle={Proc. INTERSPEECH 2023},
}
```

Speaker embedding:

```bibtex
@inproceedings{Wang2023,
  title={Wespeaker: A research and production oriented speaker embedding learning toolkit},
  author={Wang, Hongji and Liang, Chengdong and Wang, Shuai and Chen, Zhengyang and Zhang, Binbin and Xiang, Xu and Deng, Yanlei and Qian, Yanmin},
  booktitle={ICASSP 2023, IEEE International Conference on Acoustics, Speech and Signal Processing (ICASSP)},
  pages={1--5},
  year={2023},
  organization={IEEE}
}
```

Speaker clustering:

```bibtex
@article{Landini2022,
  author={Landini, Federico and Profant, J{\'a}n and Diez, Mireia and Burget, Luk{\'a}{\v{s}}},
  title={{Bayesian HMM clustering of x-vector sequences (VBx) in speaker diarization: theory, implementation and analysis on standard tasks}},
  year={2022},
  journal={Computer Speech & Language},
}
```
